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
    private var pollTask: Task<Void, Never>?
    private let launchDate = Date()
    private(set) var inflight: [String: String] = [:]   // id -> cmd
    private var jobs: [String: Job] = [:]
    private var seenIDs: Set<String> = []                // command ids already accepted (see drainInbox)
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
    private let outbox: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("harness", isDirectory: true)
        inbox = root.appendingPathComponent("inbox", isDirectory: true)
        outbox = root.appendingPathComponent("outbox", isDirectory: true)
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
        guard pollTask == nil else { return }
        // Unattended device sessions must never hit auto-lock (devicectl can't unlock).
        UIApplication.shared.isIdleTimerDisabled = true
        logger.info("[harness] started launch=\(FileLogSink.shared.launchID) root=\(self.root.path)")
        cleanOutbox()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.drainInbox()
                self?.retryPendingOutbox()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // MARK: - Inbox processing

    private func drainInbox() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return }
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let data = try? Data(contentsOf: file)
            try? FileManager.default.removeItem(at: file)
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmd = obj["cmd"] as? String else {
                logger.error("[harness] bad command file \(file.lastPathComponent)")
                continue
            }
            let id = obj["id"] as? String ?? file.deletingPathExtension().lastPathComponent
            let args = obj["args"] as? [String: Any] ?? [:]
            // `devicectl copy to` can report failure after delivering the file, and device.sh then
            // retries; a re-delivered id must never run the command twice.
            guard seenIDs.insert(id).inserted else {
                logger.warning("[harness] duplicate delivery ignored id=\(id) cmd=\(cmd)")
                continue
            }
            // One Task per command: a long command never delays the next one.
            Task { [weak self] in
                guard let self else { return }
                let response = await self.execute(id: id, cmd: cmd, args: args)
                self.writeOutbox(id: id, response: response)
            }
        }
    }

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
         "pendingOutbox": pendingOutbox.count]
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

    private static func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first
    }
}

struct HarnessError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
#endif
