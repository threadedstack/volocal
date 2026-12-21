import Foundation

private let logger = VLog.logger("sentinel")

/// Crash-loop guard for every llama call on an UNTRUSTED file (A04b R2/R3-24; D06 builds the model loader on
/// top). A sentinel (`op`, `path`) is flushed BEFORE the call and removed after it returns. A sentinel found at
/// launch means the previous process died inside that call (GGML_ASSERT, jetsam): it is only COUNTED. A path
/// becomes bad after 2 CONSECUTIVE sentinel-present launches; any completed call clears its count. Backgrounding
/// or a swipe-kill never clears a verdict by itself.
final class ModelSentinel: @unchecked Sendable {
    static let shared: ModelSentinel = {
        let s = ModelSentinel(directory: ModelSentinel.defaultDirectory)
        s.installCrashFlag()
        return s
    }()
    static let badThreshold = 2

    struct Pending: Codable, Equatable { var op: String; var path: String; var startedAt: Double; var launchCount: Int }
    private struct Store: Codable {
        var pending: [String: Pending] = [:]
        var consecutive: [String: Int] = [:]
        var bad: [String: Bool] = [:]
        var launches = 0
    }

    private let lock = NSLock()
    private let file: URL
    private let crashFlag: URL
    private var store: Store
    /// The stale sentinel found when this process started (nil when the previous run ended cleanly).
    private(set) var staleAtLaunch: Pending?
    /// True when the stale sentinel came with a crash/GGML_ASSERT flag (the verdict was immediate).
    private(set) var crashAtLaunch = false

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Volocal", isDirectory: true)
    }

    init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent("sentinel.json")
        crashFlag = directory.appendingPathComponent("crash.flag")
        store = (try? JSONDecoder().decode(Store.self, from: Data(contentsOf: file))) ?? Store()
        store.launches += 1
        // R3-24: a crash/GGML_ASSERT (SIGABRT, SIGSEGV...) during a guarded call leaves the flag. One stale
        // sentinel together with that flag is a verdict on its own; a flag with no sentinel is just cleared.
        let crashed = FileManager.default.fileExists(atPath: crashFlag.path)
        try? FileManager.default.removeItem(at: crashFlag)
        if !store.pending.isEmpty {
            for stale in store.pending.values.sorted(by: { $0.startedAt < $1.startedAt }) {
                staleAtLaunch = stale
                let k = Self.key(stale.op, stale.path)
                let n = (store.consecutive[k] ?? 0) + 1
                store.consecutive[k] = n
                let bad = n >= Self.badThreshold || crashed
                if bad { store.bad[stale.path] = true }
                logger.warning("[sentinel] stale op=\(stale.op) path=\((stale.path as NSString).lastPathComponent) consecutive=\(n) crashLog=\(crashed) bad=\(bad) launch=\(self.store.launches)")
            }
            crashAtLaunch = crashed
            store.pending = [:]
        } else {
            logger.info("[sentinel] clean launch=\(self.store.launches)")
        }
        flush()
    }

    private static func key(_ op: String, _ path: String) -> String { "\(op)|\(path)" }

    /// Flushes the sentinel before an untrusted llama call.
    func begin(op: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        store.pending[Self.key(op, path)] = Pending(op: op, path: path, startedAt: Date().timeIntervalSince1970, launchCount: store.launches)
        flush()
        logger.info("[sentinel] begin op=\(op) path=\((path as NSString).lastPathComponent)")
    }

    /// The call returned (success or a clean error): clears ITS OWN sentinel and consecutive count only, so a
    /// completed metadata read never wipes the crash count of a weight load (and overlapping calls on
    /// different paths do not overwrite each other).
    func end(op: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        store.pending[Self.key(op, path)] = nil
        store.consecutive[Self.key(op, path)] = nil
        flush()
    }

    /// Explicit verdict (D06 boot: an untrusted model that died loading twice).
    func markBad(path: String) {
        lock.lock(); defer { lock.unlock() }
        store.bad[path] = true
        flush()
    }

    func isBad(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return store.bad[path] == true
    }

    /// Consecutive stale launches for `path` (for `op`, or the highest across ops when nil).
    func consecutive(_ path: String, op: String? = nil) -> Int {
        lock.lock(); defer { lock.unlock() }
        if let op { return store.consecutive[Self.key(op, path)] ?? 0 }
        return store.consecutive.filter { $0.key.hasSuffix("|" + path) }.values.max() ?? 0
    }

    /// Installs fatal-signal handlers that drop `crash.flag` next to the sentinel (async-signal-safe: open/write/close only),
    /// then re-raise with the default action so the system crash report is unchanged.
    func installCrashFlag() {
        Self.crashFlagPath = strdup(crashFlag.path)
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP] { signal(sig, modelSentinelCrashHandler) }
    }
    fileprivate nonisolated(unsafe) static var crashFlagPath: UnsafeMutablePointer<CChar>?

    var launches: Int { lock.lock(); defer { lock.unlock() }; return store.launches }
    var pending: Pending? { lock.lock(); defer { lock.unlock() }; return store.pending.values.max(by: { $0.startedAt < $1.startedAt }) }

    /// Operator/recovery action (D06 'Retry', harness): forget the verdict for `path` (all paths when nil).
    func clearVerdict(path: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let path { store.bad[path] = nil; store.consecutive = store.consecutive.filter { !$0.key.hasSuffix("|" + path) } } else { store.bad = [:]; store.consecutive = [:] }
        flush()
    }

    /// Runs `body` between `begin` and `end`.
    /// `enforce == false` (trusted default/catalog models, R3-24) only logs a bad verdict instead of throwing.
    func guarded<T>(op: String, path: String, enforce: Bool = true, _ body: () throws -> T) throws -> T {
        if isBad(path) {
            guard !enforce else { throw GGUFError.knownBad((path as NSString).lastPathComponent) }
            logger.warning("[sentinel] bad verdict ignored (trusted) path=\((path as NSString).lastPathComponent)")
        }
        begin(op: op, path: path)
        defer { end(op: op, path: path) }
        return try body()
    }

    var snapshot: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "launches": store.launches,
            "pending": store.pending.values.max(by: { $0.startedAt < $1.startedAt }).map { ["op": $0.op, "path": ($0.path as NSString).lastPathComponent] } ?? [:],
            "crashAtLaunch": crashAtLaunch,
            "staleAtLaunch": staleAtLaunch.map { ["op": $0.op, "path": ($0.path as NSString).lastPathComponent] } ?? [:],
            "consecutive": store.consecutive.mapKeys { k -> String in
                let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
                return parts.count == 2 ? parts[0] + "|" + (parts[1] as NSString).lastPathComponent : k
            },
            "bad": store.bad.filter { $0.value }.keys.map { ($0 as NSString).lastPathComponent }.sorted(),
        ]
    }

    private func flush() {
        guard let data = try? JSONEncoder().encode(store) else { return }
        try? data.write(to: file, options: [.atomic])
    }
}

private func modelSentinelCrashHandler(_ sig: Int32) {
    if let p = ModelSentinel.crashFlagPath {
        let fd = open(p, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd >= 0 { _ = write(fd, "x", 1); close(fd) }
    }
    signal(sig, SIG_DFL)
    raise(sig)
}

private extension Dictionary {
    func mapKeys<K: Hashable>(_ f: (Key) -> K) -> [K: Value] {
        Dictionary<K, Value>(map { (f($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }
}
