#if DEBUG
import Foundation

private let logger = VLog.logger("dl")

/// D03 harness: `download_model {id | repo,file, skip_preflight?, fresh?}`, `wait_download {id, timeout}`,
/// `cancel_download {id, keepPartial?, atFraction?}`, `scan_models {}`, `fill_disk {mb | leaveMB | remove, ttl?}`.
@MainActor
enum HarnessCommandsDownload {
    nonisolated static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var fillerURL: URL { documents.appendingPathComponent("harness/filler.bin") }
    static var fillerMarker: URL { documents.appendingPathComponent("harness/filler.marker") }
    private static var fillerTimer: Task<Void, Never>?

    /// The filler's marker holds its expiry (epoch seconds), written before the first filler byte.
    static func writeFillerMarker(expiresAt: Date, in dir: URL? = nil) throws {
        let d = dir ?? fillerMarker.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data(String(expiresAt.timeIntervalSince1970).utf8).write(to: d.appendingPathComponent("filler.marker"))
    }

    /// Deletes every filler file and the marker (the `fill_disk remove` command and the expiry timer). Not download activity,
    /// so it logs under `harness`, never `dl`.
    static func removeFiller(in dir: URL? = nil) {
        let d = dir ?? fillerMarker.deletingLastPathComponent()
        let fm = FileManager.default
        var had = false
        for n in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where n.hasPrefix("filler.") && n.hasSuffix(".bin") {
            try? fm.removeItem(at: d.appendingPathComponent(n)); had = true
        }
        try? fm.removeItem(at: d.appendingPathComponent("filler.marker"))
        if had { VLog.logger("harness").info("filler removed") }
    }

    /// At launch: a filler left by a crashed or killed run is removed once its expiry has passed, so the phone is never left
    /// full. A filler that has NOT expired stays: a boot while the disk is full is exactly what `fill_disk` sets up, and the
    /// expiry timer is re-armed for the remaining time. Returns the seconds left on a kept filler, nil when nothing is kept.
    @discardableResult
    static func reapExpiredFiller(now: Date = Date(), in dir: URL? = nil) -> TimeInterval? {
        let d = dir ?? fillerMarker.deletingLastPathComponent()
        let fm = FileManager.default
        let marker = d.appendingPathComponent("filler.marker")
        let hasFiles = ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).contains { $0.hasPrefix("filler.") && $0.hasSuffix(".bin") }
        guard fm.fileExists(atPath: marker.path) || hasFiles else { return nil }
        if let text = (try? Data(contentsOf: marker)).flatMap({ String(data: $0, encoding: .utf8) }),
           let expiry = TimeInterval(text), expiry > now.timeIntervalSince1970 {
            return expiry - now.timeIntervalSince1970
        }
        removeFiller(in: d)
        return nil
    }

    private static func armFillerTimer(after seconds: TimeInterval) {
        fillerTimer?.cancel()
        fillerTimer = Task { try? await Task.sleep(for: .seconds(seconds)); if !Task.isCancelled { removeFiller() } }
    }

    nonisolated private static func freeBytes() -> Int64 {
        var st = statfs()
        guard statfs(documents.path, &st) == 0 else { return 0 }
        return Int64(st.f_bavail) * Int64(st.f_bsize)
    }

    private static func find(_ key: String) -> DownloadItem? {
        let d = ModelDownloader.shared
        if let i = d.item(key) { return i }
        let name = (key as NSString).lastPathComponent
        if let e = ModelCatalog.bundled.entry(id: key) ?? ModelCatalog.bundled.entry(filename: name), let i = d.item("\(e.hfRepo)/\(e.hfFilename)") { return i }
        return d.downloads.first { $0.spec.file == key || ($0.spec.file as NSString).lastPathComponent == name }
    }

    static func install() {
        if let left = reapExpiredFiller() { armFillerTimer(after: left) }
        let h = Harness.shared
        let dl = ModelDownloader.shared

        h.register("download_model") { args in
            let skip = (args["skip_preflight"] as? Bool) ?? false
            let spec: DownloadSpec
            if let repo = args["repo"] as? String, let file = args["file"] as? String {
                spec = try await ModelDownloader.spec(repo: repo, file: file)
            } else if let id = args["id"] as? String {
                spec = try await ModelDownloader.spec(catalogKey: id)
            } else { throw HarnessError("download_model needs id or repo+file") }
            if (args["fresh"] as? Bool) == true {
                if let it = dl.item(spec.id), !it.state.isTerminal { throw HarnessError("download \(spec.id) is active; cancel first") }
                let s = dl.store
                for u in [s.finalURL(repo: spec.repo, file: spec.file), s.partURL(repo: spec.repo, file: spec.file), s.metaURL(repo: spec.repo, file: spec.file)] {
                    try? FileManager.default.removeItem(at: u)
                }
            }
            return dl.enqueue(spec, skipPreflight: skip).json
        }

        h.register("wait_download") { args in
            guard let key = args["id"] as? String else { throw HarnessError("missing id") }
            let timeout = (args["timeout"] as? Double) ?? 300
            guard let it = find(key) else { throw HarnessError("no download for '\(key)'") }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let cur = dl.item(it.id), cur.state.isTerminal || ((args["allowPaused"] as? Bool) == true && cur.state == .paused) {
                    var j = cur.json; j["volumeFreeMB"] = freeBytes() / 1_048_576; return j
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw HarnessError("timeout waiting for \(it.id); state=\(dl.item(it.id)?.state.label ?? "?") progress=\(dl.item(it.id)?.progress ?? 0)")
        }

        h.register("await_progress") { args in
            guard let key = args["id"] as? String, let it = find(key) else { throw HarnessError("no download for id") }
            let at = (args["fraction"] as? Double) ?? 0.5
            let deadline = Date().addingTimeInterval((args["timeout"] as? Double) ?? 300)
            while Date() < deadline {
                if let cur = dl.item(it.id), cur.progress >= at || cur.state.isTerminal { return cur.json }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw HarnessError("timeout waiting for \(it.id) to reach \(at)")
        }

        h.register("cancel_download") { args in
            guard let key = args["id"] as? String, let it = find(key) else { throw HarnessError("no download for id") }
            let keep = (args["keepPartial"] as? Bool) ?? false
            let at = (args["atFraction"] as? Double) ?? 0
            let timeout = (args["timeout"] as? Double) ?? 300
            let deadline = Date().addingTimeInterval(timeout)
            while let cur = dl.item(it.id), !cur.state.isTerminal, cur.progress < at, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let at0 = dl.item(it.id)?.progress ?? 0
            dl.cancel(id: it.id, keepPartial: keep)
            _ = await dl.wait(id: it.id)
            let end = dl.item(it.id)
            return ["cancelledAtProgress": at0, "state": end?.state.label ?? "?", "bytes": end?.bytes ?? 0, "keepPartial": keep]
        }

        h.register("scan_models") { _ in
            let rows = dl.store.scan().map { ["path": $0.relativePath, "bytes": $0.bytes, "partial": $0.isPartial] as [String: Any] }
            return ["files": rows, "downloads": dl.downloads.map(\.json)]
        }

        h.register("fill_disk") { args in
            if (args["remove"] as? Bool) == true { fillerTimer?.cancel(); fillerTimer = nil; removeFiller(); return ["removed": true, "freeBytes": freeBytes()] }
            let free0 = freeBytes()
            let leaveBytes: Int64
            if let mb = (args["mb"] as? NSNumber)?.int64Value { leaveBytes = free0 - mb * 1_048_576 }
            else if let leave = (args["leaveMB"] as? NSNumber)?.int64Value { leaveBytes = leave * 1_048_576 }
            else { throw HarnessError("fill_disk needs mb, leaveMB or remove") }
            guard free0 > leaveBytes else { throw HarnessError("nothing to fill: free=\(free0)") }
            let ttl = (args["ttl"] as? Double) ?? 900
            try? FileManager.default.createDirectory(at: fillerURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeFillerMarker(expiresAt: Date().addingTimeInterval(ttl))
            // The removal timer starts BEFORE the write, so even an abandoned/timed-out fill is cleaned up.
            armFillerTimer(after: ttl)
            let url = fillerURL
            let t0 = Date()
            // iOS purges caches when space runs low, so free space can jump back up while filling: keep writing until the
            // volume really sits at the target (a few passes).
            let lanes = 4
            let written: Int64 = try await Task.detached {
                var total: Int64 = 0
                for pass in 0..<12 {
                    let need = freeBytes() - leaveBytes
                    if need < 8 * 1_048_576 { break }
                    let share = need / Int64(lanes)
                    total += try await withThrowingTaskGroup(of: Int64.self) { group in
                        for lane in 0..<lanes {
                            let f = url.deletingLastPathComponent().appendingPathComponent(lane == 0 ? "filler.bin" : "filler.\(lane).bin")
                            group.addTask {
                                if pass == 0 { FileManager.default.createFile(atPath: f.path, contents: nil) }
                                let h = try FileHandle(forWritingTo: f)
                                defer { try? h.close() }
                                try h.seekToEnd()
                                let chunk = Data(repeating: 0xA5, count: 16 * 1_048_576)
                                var n: Int64 = 0
                                while n < share {
                                    try Task.checkCancellation()
                                    if !FileManager.default.fileExists(atPath: f.path) { break }
                                    let m = min(Int64(chunk.count), share - n)
                                    try h.write(contentsOf: m == Int64(chunk.count) ? chunk : chunk.prefix(Int(m)))
                                    n += m
                                }
                                try h.synchronize()
                                return n
                            }
                        }
                        var sum: Int64 = 0
                        for try await n in group { sum += n }
                        return sum
                    }
                    try await Task.sleep(for: .milliseconds(1500))
                }
                return total
            }.value
            return ["filledBytes": written, "freeBytes": freeBytes(), "freeMB": freeBytes() / 1_048_576, "ttlSeconds": ttl,
                    "ms": Date().timeIntervalSince(t0) * 1000]
        }
    }
}
#endif
