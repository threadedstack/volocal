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
@MainActor
final class Harness {
    static let shared = Harness()

    typealias Handler = @MainActor (_ args: [String: Any]) async throws -> Any?

    private var handlers: [String: Handler] = [:]
    private var stateProviders: [String: @MainActor () -> Any] = [:]
    private var pollTask: Task<Void, Never>?
    private let launchDate = Date()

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
        logger.info("HARNESS started root=\(self.root.path, privacy: .public)")
        cleanOutbox()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.drainInbox()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    // MARK: - Inbox processing

    private func drainInbox() async {
        guard let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else { return }
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let data = try? Data(contentsOf: file)
            try? FileManager.default.removeItem(at: file)
            guard let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cmd = obj["cmd"] as? String else {
                logger.error("HARNESS bad command file \(file.lastPathComponent, privacy: .public)")
                continue
            }
            let id = obj["id"] as? String ?? file.deletingPathExtension().lastPathComponent
            let args = obj["args"] as? [String: Any] ?? [:]
            await run(id: id, cmd: cmd, args: args)
        }
    }

    private func run(id: String, cmd: String, args: [String: Any]) async {
        logger.info("HARNESS cmd id=\(id, privacy: .public) cmd=\(cmd, privacy: .public)")
        var response: [String: Any] = ["id": id, "cmd": cmd]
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
        let ok = response["ok"] as? Bool ?? false
        logger.info("HARNESS done id=\(id, privacy: .public) ok=\(ok)")
        let url = outbox.appendingPathComponent("\(id).json")
        if let data = try? JSONSerialization.data(withJSONObject: response, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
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
        register("ping") { _ in "pong" }

        register("state") { [unowned self] _ in
            var out: [String: Any] = ["uptime": Date().timeIntervalSince(self.launchDate)]
            for (key, provider) in self.stateProviders { out[key] = provider() }
            return out
        }

        register("sleep") { args in
            let seconds = (args["seconds"] as? Double) ?? 1
            try await Task.sleep(for: .seconds(seconds))
            return seconds
        }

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
