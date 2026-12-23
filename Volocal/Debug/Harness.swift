#if DEBUG
import Foundation
import OSLog
import UIKit

private let logger = VLog.logger("harness")

/// DEBUG-only on-device automation harness.
///
/// The Mac side (`scripts/device.sh`) drops JSON command files into
/// `Documents/harness/inbox/<id>.json` via `devicectl device copy to`. The app polls
/// the inbox, runs the named command and writes `Documents/harness/outbox/<id>.json`
/// (`{"id","ok","result","error"}`), which the Mac pulls back with `copy from`.
///
/// Command file: `{"id": "abc", "cmd": "name", "args": {...}}`.
/// Features register their own commands with `Harness.shared.register`.
///
/// Every command runs in its own `Task` (a blocking `wait_turn`/`sleep` never stalls `ping`);
/// responses carry in-app monotonic start/end timestamps so timing is never measured from the
/// Mac side. Long jobs can be started with `Harness.startJob` and collected with `await`.
@MainActor
final class Harness {
    static let shared = Harness()

    typealias Handler = @MainActor (_ args: [String: Any]) async throws -> Any?

    private var handlers: [String: Handler] = [:]
    private var stateProviders: [String: @MainActor () -> Any] = [:]
    private let launchDate = Date()
    private(set) var inflight: [String: String] = [:]   // id -> cmd
    private var jobs: [String: Job] = [:]
    /// Reads the inbox off the main thread, dedupes ids (bounded) and publishes `status.json`.
    let pump: InboxPump
    private var heartbeatTask: Task<Void, Never>?
    /// Finished jobs are kept for `await`/`jobs` only this long / this many (running jobs are never pruned).
    static let maxFinishedJobs = 32
    static let finishedJobTTL: TimeInterval = 600
    private var pendingOutbox: [String: Data] = [:]      // results whose write failed (ENOSPC); retried each poll

    /// True when running as the host app of `VolocalTests`: the app must not load models or
    /// start the harness (a second resident LLM would blow the memory budget).
    nonisolated static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.arguments.contains("-VolocalTestHost")
    }

    nonisolated static var buildConfig: String {
        #if PERF
        return "Perf"
        #else
        return "Debug"
        #endif
    }

    struct Job {
        let id: String
        let name: String
        let startedMs: Double
        var finishedMs: Double?
        var response: [String: Any]?
        var task: Task<Void, Never>?
    }

    let root: URL
    private let inbox: URL
    let outbox: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("harness", isDirectory: true)
        inbox = root.appendingPathComponent("inbox", isDirectory: true)
        outbox = root.appendingPathComponent("outbox", isDirectory: true)
        pump = InboxPump(inbox: inbox, statusURL: root.appendingPathComponent("status.json"))
        for dir in [inbox, outbox] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        registerBuiltins()
    }

    func register(_ name: String, _ handler: @escaping Handler) {
        handlers[name] = handler
    }

    /// Adds a section to the `state` command's output.
    func registerState(_ key: String, _ provider: @escaping @MainActor () -> Any) {
        stateProviders[key] = provider
    }

    func start() {
        guard heartbeatTask == nil else { return }
        // Unattended device sessions must never hit auto-lock (devicectl can't unlock).
        SceneTracker.shared.keepAwake(true, for: .harness)
        logger.info("[harness] started launch=\(FileLogSink.shared.launchID) root=\(self.root.path)")
        cleanOutbox()
        // The inbox pump runs on its own thread: a handler that blocks the main thread cannot stall it
        // (it keeps accepting commands, deduping and publishing `status.json` with `mainBlocked`).
        pump.start { [weak self] id, cmd, args in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pump.markStarted(id)
                let response = await self.execute(id: id, cmd: cmd, args: args.value)
                self.writeOutbox(id: id, response: response)
            }
        }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.pump.mainTick(jobs: self.jobs.count, runningJobs: self.jobs.values.filter { $0.response == nil }.count)
                self.pruneJobs()
                self.retryPendingOutbox()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Drops finished jobs older than `finishedJobTTL` and beyond the newest `maxFinishedJobs`.
    @discardableResult
    func pruneJobs(maxFinished: Int = Harness.maxFinishedJobs, ttl: TimeInterval = Harness.finishedJobTTL,
                   nowMs: Double = FileLogSink.monotonicMs()) -> Int {
        let finished = jobs.values.filter { $0.finishedMs != nil }.sorted { ($0.finishedMs ?? 0) > ($1.finishedMs ?? 0) }
        var drop: [String] = []
        for (i, j) in finished.enumerated() where i >= maxFinished || nowMs - (j.finishedMs ?? nowMs) > ttl * 1000 { drop.append(j.id) }
        for id in drop { jobs[id] = nil }
        return drop.count
    }

    var jobCount: Int { jobs.count }

    /// Runs one command and builds its response (also used by `cancel_after` and jobs).
    func execute(id: String, cmd: String, args: [String: Any]) async -> [String: Any] {
        let startMs = FileLogSink.monotonicMs()
        logger.info("[harness] cmd id=\(id) cmd=\(cmd) t=\(String(format: "%.1f", startMs))")
        inflight[id] = cmd
        defer { inflight[id] = nil }
        var response: [String: Any] = ["id": id, "cmd": cmd, "startMs": startMs, "launch": FileLogSink.shared.launchID]
        if let handler = handlers[cmd] {
            do {
                let result = try await handler(args)
                response["ok"] = true
                response["result"] = Self.jsonSafe(result ?? NSNull())
            } catch {
                response["ok"] = false
                response["error"] = String(describing: error)
            }
        } else {
            response["ok"] = false
            response["error"] = "unknown command '\(cmd)'. known: \(handlers.keys.sorted().joined(separator: ","))"
        }
        let endMs = FileLogSink.monotonicMs()
        response["endMs"] = endMs
        let ok = response["ok"] as? Bool ?? false
        logger.info("[harness] done id=\(id) cmd=\(cmd) ok=\(ok) ms=\(String(format: "%.1f", endMs - startMs))")
        return response
    }

    /// Writes `outbox/<id>.json`. On failure (disk full) the bytes are held in memory and
    /// retried every poll, so the agent sees the real result later rather than only a timeout.
    private func writeOutbox(id: String, response: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: response, options: [.prettyPrinted, .sortedKeys]) else {
            logger.error("[harness] response for \(id) not serialisable")
            return
        }
        do {
            try data.write(to: outbox.appendingPathComponent("\(id).json"), options: .atomic)
        } catch {
            logger.error("[harness] outbox write failed id=\(id) error=\(error.localizedDescription); will retry")
            pendingOutbox[id] = data
        }
    }

    private func retryPendingOutbox() {
        for (id, data) in pendingOutbox {
            if (try? data.write(to: outbox.appendingPathComponent("\(id).json"), options: .atomic)) != nil {
                pendingOutbox[id] = nil
            }
        }
    }

    // MARK: - Jobs (long-running commands that return immediately)

    /// Runs `cmd` in the background and returns a job id; collect with the `await` command.
    func startJob(cmd: String, args: [String: Any]) -> String {
        let id = "job\(jobs.count + 1)-\(UUID().uuidString.prefix(4).lowercased())"
        var job = Job(id: id, name: cmd, startedMs: FileLogSink.monotonicMs())
        job.task = Task { [weak self] in
            guard let self else { return }
            let response = await self.execute(id: id, cmd: cmd, args: args)
            self.jobs[id]?.response = response
            self.jobs[id]?.finishedMs = FileLogSink.monotonicMs()
            self.pruneJobs()
        }
        jobs[id] = job
        return id
    }

    func awaitJob(id: String, timeout: Double) async throws -> Any {
        guard jobs[id] != nil else { throw HarnessError("unknown job \(id)") }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let r = jobs[id]?.response {
                if (r["ok"] as? Bool) == false { throw HarnessError("job \(id) (\(jobs[id]?.name ?? "?")) failed: \(r["error"] ?? "?")") }
                return Self.jsonSafe(r)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw HarnessError("timeout waiting for job \(id) (\(jobs[id]?.name ?? "?"))")
    }

    var jobSummaries: [[String: Any]] {
        jobs.values.sorted { $0.startedMs < $1.startedMs }.map {
            ["id": $0.id, "cmd": $0.name, "done": $0.response != nil, "startedMs": $0.startedMs]
        }
    }

    /// Converts arbitrary values into JSONSerialization-safe values.
    static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let v as [String: Any]: return v.mapValues { jsonSafe($0) }
        case let v as [Any]: return v.map { jsonSafe($0) }
        case is String, is NSNumber, is NSNull: return value
        case let v as Bool: return v
        case let v as Int: return v
        case let v as Double: return v
        case let v as Float: return Double(v)
        default: return String(describing: value)
        }
    }

    private func cleanOutbox() {
        let cutoff = Date().addingTimeInterval(-3600)
        let files = (try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < cutoff { try? FileManager.default.removeItem(at: f) }
        }
    }

    // MARK: - Built-in commands

    private func registerBuiltins() {
        register("ping") { _ in ["pong": true, "monoMs": FileLogSink.monotonicMs()] }

        register("state") { [unowned self] _ in self.stateSnapshot() }

        // `{"ms":5000}` or `{"seconds":5}`.
        register("sleep") { args in
            let seconds = (args["ms"] as? Double).map { $0 / 1000 } ?? (args["seconds"] as? Double) ?? 1
            try await Task.sleep(for: .seconds(seconds))
            return ["sleptSeconds": seconds]
        }

        register("await") { [unowned self] args in
            guard let id = args["id"] as? String else { throw HarnessError("missing id") }
            return try await self.awaitJob(id: id, timeout: (args["timeout"] as? Double) ?? 60)
        }
        register("harness_stats") { [unowned self] _ in self.pump.snapshot().merging(["jobs": self.jobs.count]) { a, _ in a } }
        // Deliberately blocks the main thread (test/diagnostic for the off-main inbox pump).
        register("block_main") { args in
            let ms = (args["ms"] as? Double) ?? 1000
            Thread.sleep(forTimeInterval: ms / 1000)
            return ["blockedMs": ms]
        }
        register("jobs") { [unowned self] _ in self.jobSummaries }

        // Writes outbox/<name>.png from the key window.
        register("screenshot") { [unowned self] args in
            let name = (args["name"] as? String) ?? "screenshot"
            guard let window = Self.keyWindow() else { throw HarnessError("no key window") }
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
            let image = renderer.image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            guard let png = image.pngData() else { throw HarnessError("png encode failed") }
            let url = self.outbox.appendingPathComponent("\(name).png")
            try png.write(to: url, options: .atomic)
            return "harness/outbox/\(name).png"
        }

        // Exports this process's app-subsystem logs to outbox/<name>.log.
        register("logs") { [unowned self] args in
            let name = (args["name"] as? String) ?? "app"
            let sinceSeconds = args["since"] as? Double
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let start = sinceSeconds.map { Date().addingTimeInterval(-$0) } ?? self.launchDate
            let position = store.position(date: start)
            let predicate = NSPredicate(format: "subsystem == %@", VLog.subsystem)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var lines: [String] = []
            for case let entry as OSLogEntryLog in try store.getEntries(at: position, matching: predicate) {
                lines.append("\(formatter.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)")
            }
            let url = self.outbox.appendingPathComponent("\(name).log")
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            return ["path": "harness/outbox/\(name).log", "lines": lines.count]
        }
    }

    /// Full `state` dump (all providers) with the launch identity.
    func stateSnapshot() -> [String: Any] {
        var out: [String: Any] = ["uptime": Date().timeIntervalSince(launchDate)]
        for (key, provider) in stateProviders { out[key] = provider() }
        out["launch"] = launchInfo()
        return out
    }

    func launchInfo() -> [String: Any] {
        ["id": FileLogSink.shared.launchID, "config": Self.buildConfig,
         "offline": OfflineGuard.shared.enabled, "testHost": Self.isTestHost,
         "inflight": inflight.values.sorted(), "logSink": FileLogSink.shared.stats,
         "pendingOutbox": pendingOutbox.count, "jobs": jobs.count, "pump": pump.snapshot()]
    }

    /// Resolves a single state key like `pipeline.state` or `models.downloads[0].progress`
    /// by evaluating only the root provider.
    func stateValue(forKey key: String) -> Any {
        let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
        guard let root = parts.first else { return NSNull() }
        let rootName = root.split(separator: "[").first.map(String.init) ?? root
        var value: Any
        if rootName == "launch" { value = launchInfo() }
        else if let provider = stateProviders[rootName] { value = provider() }
        else { return NSNull() }
        let path = (root.contains("[") ? String(root.dropFirst(rootName.count)) : "")
            + (parts.count > 1 ? "." + parts[1] : "")
        return Self.resolve(path: path, in: value)
    }

    /// Walks `.a.b[0].c` / `[1]` paths through dictionaries and arrays (NSNull if absent).
    nonisolated static func resolve(path: String, in root: Any) -> Any {
        var current: Any = root
        var token = ""
        func step(_ t: String) -> Bool {
            guard !t.isEmpty else { return true }
            if let idx = Int(t) {
                guard let arr = current as? [Any], arr.indices.contains(idx) else { return false }
                current = arr[idx]
            } else {
                guard let dict = current as? [String: Any], let v = dict[t] else { return false }
                current = v
            }
            return true
        }
        for ch in path {
            if ch == "." || ch == "[" { if !step(token) { return NSNull() }; token = "" }
            else if ch == "]" { if !step(token) { return NSNull() }; token = "" }
            else { token.append(ch) }
        }
        return step(token) ? current : NSNull()
    }

    static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first
    }
}

/// Bounded FIFO set of command ids: the oldest id is evicted at `capacity`, so memory stays flat
/// however many commands a long session runs (redelivery windows are seconds, capacity is thousands).
struct BoundedIDSet {
    let capacity: Int
    private var members: Set<String> = []
    private var order: [String] = []
    private var head = 0
    init(capacity: Int) { self.capacity = max(1, capacity) }
    var count: Int { members.count }
    mutating func insert(_ id: String) -> Bool {
        guard members.insert(id).inserted else { return false }
        order.append(id)
        while members.count > capacity {
            members.remove(order[head]); head += 1
            if head > 256 && head * 2 > order.count { order.removeFirst(head); head = 0 }
        }
        return true
    }
}

struct UncheckedArgs: @unchecked Sendable { let value: [String: Any] }

/// Polls `inbox/` on a dedicated background task (never the main actor), dedupes ids and hands each
/// command to the main actor without awaiting it. Publishes `status.json` so the Mac side can tell
/// "main thread blocked" from "harness dead".
final class InboxPump: @unchecked Sendable {
    typealias Deliver = @Sendable (_ id: String, _ cmd: String, _ args: UncheckedArgs) -> Void
    private let inbox: URL
    private let statusURL: URL
    private let lock = NSLock()
    private var seen: BoundedIDSet
    private var accepted = 0
    private var duplicates = 0
    private var started = 0
    private var queued: [String: Double] = [:]      // id -> monotonic ms accepted, not yet started on main
    private var lastMainTickMs = FileLogSink.monotonicMs()
    private var jobs = 0
    private var runningJobs = 0
    private var task: Task<Void, Never>?
    var pollIntervalMs: UInt64 = 100
    /// How long an unreadable command file may still be arriving.
    static let arrivalGrace: TimeInterval = 3

    init(inbox: URL, statusURL: URL, seenCapacity: Int = 1024) {
        self.inbox = inbox
        self.statusURL = statusURL
        self.seen = BoundedIDSet(capacity: seenCapacity)
    }

    func start(deliver: @escaping Deliver) {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        let interval = pollIntervalMs
        task = Task.detached(priority: .userInitiated) { [weak self] in
            var lastStatus = ""
            var lastWrite = 0.0
            while !Task.isCancelled {
                guard let self else { return }
                self.drain(deliver)
                let snap = self.statusJSON()
                let now = FileLogSink.monotonicMs()
                if snap.key != lastStatus || now - lastWrite > 1000 {
                    try? snap.data.write(to: self.statusURL, options: .atomic)
                    lastStatus = snap.key; lastWrite = now
                }
                try? await Task.sleep(nanoseconds: interval * 1_000_000)
            }
        }
    }

    func stop() { lock.lock(); task?.cancel(); task = nil; lock.unlock() }

    func mainTick(jobs: Int, runningJobs: Int) {
        lock.lock(); lastMainTickMs = FileLogSink.monotonicMs(); self.jobs = jobs; self.runningJobs = runningJobs; lock.unlock()
    }

    func markStarted(_ id: String) {
        lock.lock(); queued[id] = nil; started += 1; lock.unlock()
    }

    private func drain(_ deliver: Deliver) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return }
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let data = try? Data(contentsOf: file)
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmd = obj["cmd"] as? String else {
                // A file that is still being copied in reads as incomplete JSON: it stays for the next poll. Only one
                // that has not changed for a while is bad.
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, Date().timeIntervalSince(modified) < Self.arrivalGrace { continue }
                try? FileManager.default.removeItem(at: file)
                logger.error("[harness] bad command file \(file.lastPathComponent)")
                continue
            }
            try? FileManager.default.removeItem(at: file)
            let id = obj["id"] as? String ?? file.deletingPathExtension().lastPathComponent
            let args = obj["args"] as? [String: Any] ?? [:]
            // `devicectl copy to` can report failure after delivering the file, and device.sh then
            // retries; a re-delivered id must never run the command twice.
            lock.lock()
            let fresh = seen.insert(id)
            if fresh { accepted += 1; queued[id] = FileLogSink.monotonicMs() } else { duplicates += 1 }
            lock.unlock()
            guard fresh else {
                logger.warning("[harness] duplicate delivery ignored id=\(id) cmd=\(cmd)")
                continue
            }
            deliver(id, cmd, UncheckedArgs(value: args))
        }
    }

    func snapshot() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let now = FileLogSink.monotonicMs()
        let age = now - lastMainTickMs
        return ["monoMs": now, "mainTickAgeMs": age, "mainBlocked": age > 1500,
                "accepted": accepted, "duplicates": duplicates, "started": started,
                "queued": queued.keys.sorted(), "seenIDs": seen.count, "seenCapacity": seen.capacity,
                "jobsHeld": jobs, "jobsRunning": runningJobs]
    }

    private func statusJSON() -> (key: String, data: Data) {
        var snap = snapshot()
        // `key` ignores the clock fields so an idle harness is not rewritten every poll.
        var k = snap; k["monoMs"] = nil; k["mainTickAgeMs"] = nil
        let key = String(describing: k.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })
        snap["pid"] = ProcessInfo.processInfo.processIdentifier
        let data = (try? JSONSerialization.data(withJSONObject: snap, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        return (key, data)
    }
}

struct HarnessError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
#endif
