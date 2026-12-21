#if DEBUG
import Foundation

/// DEBUG-only append-only log file per launch: `Documents/harness/logs/<launchID>.log`.
///
/// Line format: `<monotonic ms> <launchID> <LEVEL> [<category>] <message>` (message newlines
/// escaped). Every line is written with a single `write(2)` on an `O_APPEND` descriptor, so
/// it is on disk (OS buffers) as soon as `append` returns and survives a process kill.
///
/// Write failures (ENOSPC etc.) never throw or drop lines silently: lines are kept in a bounded
/// memory ring and flushed (in order) ahead of the next successful append. `failedWrites`
/// counts failures so the harness can surface them.
final class FileLogSink: @unchecked Sendable {
    static let shared = FileLogSink(directory: defaultDirectory, launchID: makeLaunchID())

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("harness/logs", isDirectory: true)
    }

    static func makeLaunchID() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "\(f.string(from: Date()))-\(UUID().uuidString.prefix(4).lowercased())"
    }

    /// Monotonic milliseconds since boot (does not jump with wall-clock changes).
    static func monotonicMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }

    let launchID: String
    let directory: URL
    let fileURL: URL
    let ringCapacity: Int
    /// Test seam: returns bytes written (or -1 on failure). nil = real `write(2)`.
    var writeOverride: ((Int32, Data) -> Int)?

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var ring: [String] = []
    private(set) var failedWrites = 0
    private(set) var droppedLines = 0
    private(set) var linesWritten = 0

    init(directory: URL, launchID: String, ringCapacity: Int = 2000, keepFiles: Int = 30) {
        self.directory = directory
        self.launchID = launchID
        self.ringCapacity = ringCapacity
        self.fileURL = directory.appendingPathComponent("\(launchID).log")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        prune(keep: keepFiles)
        // An offline-proof launch (`-VolocalOffline 1`, X01) starts from a log slate holding only offline launches, so a
        // check reading "the logs of the offline boots" never sees download/remote lines of earlier online launches.
        if UserDefaults.standard.bool(forKey: "VolocalOffline") {
            FileManager.default.createFile(atPath: fileURL.deletingPathExtension().appendingPathExtension("offline").path, contents: Data())
            for f in Self.logFiles(in: directory) where f != fileURL
                && !FileManager.default.fileExists(atPath: f.deletingPathExtension().appendingPathExtension("offline").path) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    private static func logFiles(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "log" }
    }

    deinit { if fd >= 0 { close(fd) } }

    func append(category: String, level: String, message: String) {
        let escaped = message.replacingOccurrences(of: "\n", with: "\\n")
        let line = String(format: "%.1f", Self.monotonicMs()) + " \(launchID) \(level) [\(category)] \(escaped)\n"
        lock.lock()
        defer { lock.unlock() }
        ring.append(line)
        if ring.count > ringCapacity {
            ring.removeFirst(ring.count - ringCapacity)
            droppedLines += 1
        }
        flushLocked()
    }

    /// Lines still waiting for a successful write (non-empty only after write failures).
    var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return ring.count }

    func flush() { lock.lock(); defer { lock.unlock() }; flushLocked() }

    var stats: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["file": fileURL.lastPathComponent, "linesWritten": linesWritten, "failedWrites": failedWrites,
                "pending": ring.count, "dropped": droppedLines]
    }

    private func flushLocked() {
        if fd < 0 {
            fd = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            if fd < 0 { failedWrites += 1; return }
        }
        while let line = ring.first {
            let data = Data(line.utf8)
            let n = writeOverride?(fd, data) ?? data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
            if n == data.count {
                ring.removeFirst()
                linesWritten += 1
            } else {
                // Partial or failed write: a partial line would corrupt the file, so only
                // retry whole lines later. (A short write on a regular file means disk full.)
                failedWrites += 1
                return
            }
        }
    }

    private func prune(keep: Int) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.count >= keep {
            for f in files.prefix(files.count - keep + 1) where f != fileURL {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}
#endif
