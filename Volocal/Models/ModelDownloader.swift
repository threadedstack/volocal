import Foundation
import Combine
import UIKit
import Darwin

private let logger = VLog.logger("dl")

enum DownloadKind: String, Codable, Sendable { case pack }

/// What to download. `sha256` is mandatory (HF tree LFS oid or the bundled catalog); `url` overrides the HF resolve URL (a catalog entry's own download URL, tests).
struct DownloadSpec: Codable, Equatable, Sendable {
    var repo: String
    var file: String
    var size: Int64
    var sha256: String?
    var url: URL?
    /// V01: downloads queued right after this one finishes (a vision model's projector). A cancelled or failed model does not
    /// chain them; they are persisted with the spec, so a relaunch mid-model still ends with the projector.
    var companions: [DownloadSpec]?
    /// What the file is. nil is a model (`.gguf`); a pack is a knowledge pack file (`.vkp`, a SQLite file) in the store's own directory.
    var kind: DownloadKind?
    /// A pack only: the space the install needs besides the file itself (the pack's rows are copied while the file still exists).
    var installBytes: Int64?

    var isPack: Bool { kind == .pack }
    var id: String { "\(repo)/\(file)" }
    var resolveURL: URL? {
        if let url { return url }
        let enc = file.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }.joined(separator: "/")
        return URL(string: "https://\(HFClient.host)/\(repo)/resolve/main/\(enc)")
    }
}

enum DownloadState: Equatable, Sendable {
    case queued, preflight, downloading, paused, verifying, done
    case failed(DownloadError)
    case cancelled

    var label: String {
        switch self {
        case .queued: return "queued"
        case .preflight: return "preflight"
        case .downloading: return "downloading"
        case .paused: return "paused"
        case .verifying: return "verifying"
        case .done: return "done"
        case .failed(let e): return "failed:\(e.code)"
        case .cancelled: return "cancelled"
        }
    }
    var isTerminal: Bool {
        switch self { case .done, .failed, .cancelled: return true; default: return false }
    }
}

struct DownloadItem: Identifiable, Equatable, Sendable {
    var spec: DownloadSpec
    var state: DownloadState = .queued
    var bytes: Int64 = 0
    var total: Int64 = 0
    var speedBps: Double = 0
    var etaSeconds: Double?
    var resumedFromBytes: Int64 = 0
    var attempts = 0
    var skipPreflight = false
    var finalPath: String?
    var elapsedMs: Double = 0
    var avgMBps: Double = 0
    var cpuPercent: Double = 0

    var id: String { spec.id }
    var progress: Double { total > 0 ? min(1, Double(bytes) / Double(total)) : 0 }
    var error: DownloadError? { if case .failed(let e) = state { return e }; return nil }

    var json: [String: Any] {
        var o: [String: Any] = ["id": id, "repo": spec.repo, "file": spec.file, "state": state.label, "progress": progress,
                                "bytes": bytes, "total": total, "speedMBps": speedBps / 1_048_576,
                                "resumedFromBytes": resumedFromBytes, "attempts": attempts, "avgMBps": avgMBps,
                                "cpuPercent": cpuPercent, "elapsedMs": elapsedMs]
        if let etaSeconds { o["etaSeconds"] = etaSeconds }
        if let finalPath { o["path"] = finalPath }
        if let error { o["error"] = error.description; o["errorCode"] = error.code }
        return o
    }
}

/// D03: downloads GGUF models from HuggingFace with progress, resume after pause/kill, mandatory sha256, cancel and a
/// free-space preflight. One transfer at a time (6 GB device, storage); the rest queue. The screen stays awake while
/// anything is active; the app pausing (`inactive`/`background`) flushes the `.part` and the transfer resumes on `active`.
@MainActor
final class ModelDownloader: ObservableObject {
    static let shared = ModelDownloader()

    @Published private(set) var downloads: [DownloadItem] = []

    let store: ModelFileStore
    private let freeForPreflight: @Sendable () -> Int64
    private let freeRaw: @Sendable () -> Int64
    private let sessionConfig: URLSessionConfiguration?
    private let tokenProvider: @Sendable () -> String?
    private let setIdleTimerDisabled: (Bool) -> Void
    private let persistQueue: Bool
    private let progressInterval: Duration
    private let retryDelay: (Int) -> Duration
    private let reserveCheckBytes: Int64

    private var active: (id: String, transfer: DownloadTransfer)?
    private var pump: Task<Void, Never>?
    private var userStops: [String: DownloadTransfer.Stop] = [:]
    private var keepPartialOnCancel: Set<String> = []
    private var appActive = true
    private var waiters: [String: [CheckedContinuation<DownloadItem, Never>]] = [:]
    static let reserveBytes: Int64 = 64 * 1024 * 1024
    static let maxAttempts = 4

    init(store: ModelFileStore = .shared,
         freeForPreflight: @escaping @Sendable () -> Int64 = { ModelFileStore.freeForImportantUsage() },
         freeRaw: @escaping @Sendable () -> Int64 = { ModelFileStore.freeRaw() },
         sessionConfig: URLSessionConfiguration? = nil,
         tokenProvider: @escaping @Sendable () -> String? = { (try? Keychain.app.get(account: HFClient.tokenAccount)) ?? nil },
         setIdleTimerDisabled: @escaping (Bool) -> Void = { on in MainActor.assumeIsolated { SceneTracker.shared.keepAwake(on, for: .download) } },
         persistQueue: Bool = true,
         progressInterval: Duration = .milliseconds(800),
         retryDelay: @escaping (Int) -> Duration = { .seconds(2 * $0) },
         reserveCheckBytes: Int64 = DownloadTransfer.defaultReserveCheckBytes) {
        self.reserveCheckBytes = reserveCheckBytes
        self.store = store; self.freeForPreflight = freeForPreflight; self.freeRaw = freeRaw; self.sessionConfig = sessionConfig
        self.tokenProvider = tokenProvider; self.setIdleTimerDisabled = setIdleTimerDisabled; self.persistQueue = persistQueue
        self.progressInterval = progressInterval; self.retryDelay = retryDelay
    }

    // MARK: Spec resolution

    /// A download spec for any HF file: size and sha256 come from the repo tree (LFS oid). A file without an LFS oid has no
    /// checksum, which is refused (`noChecksum`).
    /// `withProjector`: for a model file of a vision repo the default projector (PocketPal's pick, `HFParse.defaultProjector`) is
    /// attached as a companion and downloads after the model.
    static func spec(repo: String, file: String, withProjector: Bool = true, hf: HFClient = .shared) async throws -> DownloadSpec {
        guard ModelFileStore.validSegments(repo: repo, file: file) else { throw DownloadError.invalidSpec("\(repo)/\(file)") }
        let files = try await hf.tree(repo: repo)
        guard let f = files.first(where: { $0.path == file }) else { throw DownloadError.invalidSpec("\(file) not in \(repo)") }
        guard let sha = f.sha256 else { throw DownloadError.noChecksum }
        var spec = DownloadSpec(repo: repo, file: file, size: f.size, sha256: sha, url: nil)
        if withProjector, !f.isMMProj, let p = projectorSpec(for: file, repo: repo, in: files) { spec.companions = [p] }
        return spec
    }

    /// The default projector of `modelFile` in the repo tree `files` as a download spec, nil when the repo has none (text-only) or
    /// the projector has no checksum.
    static func projectorSpec(for modelFile: String, repo: String, in files: [HFFile]) -> DownloadSpec? {
        guard let p = HFParse.defaultProjector(for: modelFile, in: files) else { return nil }
        guard let sha = p.sha256, ModelFileStore.validSegments(repo: repo, file: p.path) else {
            logger.warning("projector \(repo)/\(p.path) skipped: no checksum or bad path")
            return nil
        }
        return DownloadSpec(repo: repo, file: p.path, size: p.size, sha256: sha, url: nil)
    }

    /// Spec for a bundled-catalog entry (catalog id or file name). Uses the catalog's sha256 when present, else the HF tree.
    /// A catalog entry's projector is the entry's own `mmproj` (size and sha256 pinned in the catalog), queued after the model.
    static func spec(catalogKey: String, withProjector: Bool = true, hf: HFClient = .shared) async throws -> DownloadSpec {
        let c = ModelCatalog.bundled
        guard let e = c.entry(id: catalogKey) ?? c.entry(filename: (catalogKey as NSString).lastPathComponent) else {
            throw DownloadError.invalidSpec("unknown catalog id \(catalogKey)")
        }
        guard ModelFileStore.validSegments(repo: e.hfRepo, file: e.hfFilename) else { throw DownloadError.invalidSpec(e.id) }
        let projectors = e.mmproj.map { [$0.spec] }
        if let sha = e.sha256 {
            return DownloadSpec(repo: e.hfRepo, file: e.hfFilename, size: e.sizeBytes, sha256: sha, url: e.download, companions: withProjector ? projectors : nil)
        }
        var s = try await spec(repo: e.hfRepo, file: e.hfFilename, withProjector: false, hf: hf)
        s.companions = withProjector ? projectors : nil
        return s
    }

    // MARK: Control

    /// Queues `spec` (replacing a finished/failed row of the same id; an active or queued one is returned as is).
    @discardableResult
    func enqueue(_ spec: DownloadSpec, skipPreflight: Bool = false) -> DownloadItem {
        if let i = downloads.firstIndex(where: { $0.id == spec.id }) {
            if !downloads[i].state.isTerminal { return downloads[i] }
            downloads.remove(at: i)
        }
        var item = DownloadItem(spec: spec)
        item.total = spec.size
        item.skipPreflight = skipPreflight
        item.bytes = store.size(of: store.partURL(spec))
        downloads.insert(item, at: 0)
        logger.info("queued id=\(spec.id) size=\(spec.size) part=\(item.bytes)")
        persist()
        updateIdleTimer()
        startPump()
        return item
    }

    func item(_ id: String) -> DownloadItem? { downloads.first { $0.id == id } }

    /// Suspends until the download reaches a terminal state (done / failed / cancelled).
    func wait(id: String) async -> DownloadItem? {
        guard let it = item(id) else { return nil }
        if it.state.isTerminal { return it }
        return await withCheckedContinuation { waiters[id, default: []].append($0) }
    }

    func cancel(id: String, keepPartial: Bool = false) {
        guard let it = item(id), !it.state.isTerminal else { return }
        if keepPartial { keepPartialOnCancel.insert(id) } else { keepPartialOnCancel.remove(id) }
        if active?.id == id {
            userStops[id] = .cancel
            active?.transfer.stop(.cancel)
        } else {
            finish(id, .cancelled)
            if !keepPartial { removePart(it.spec) }
            logger.info("cancel id=\(id) queued keepPartial=\(keepPartial)")
        }
    }

    /// The app left the foreground (`false`) or came back (`true`).
    func setAppActive(_ isActive: Bool) {
        guard isActive != appActive else { return }
        appActive = isActive
        if !isActive {
            if let a = active { userStops[a.id] = .pause; a.transfer.stop(.pause); logger.info("pause id=\(a.id) reason=inactive") }
        } else {
            var any = false
            for i in downloads.indices where downloads[i].state == .paused { downloads[i].state = .queued; any = true }
            if any || !downloads.isEmpty { logger.info("app active: auto-resume") }
            startPump()
        }
        updateIdleTimer()
    }

    /// After a kill/relaunch: re-queue whatever `downloads.json` says was unfinished; each resumes from its `.part`.
    func resumeInterrupted() {
        guard let data = try? Data(contentsOf: store.queueURL), let specs = try? JSONDecoder().decode([DownloadSpec].self, from: data) else { return }
        for s in specs where item(s.id) == nil { logger.info("relaunch resume id=\(s.id)"); enqueue(s) }
    }

    // MARK: Pump

    private func startPump() {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            await self?.drain()
            self?.pump = nil
            // Something may have been queued while the loop was finishing.
            if let self, self.appActive, self.downloads.contains(where: { $0.state == .queued }) { self.startPump() }
        }
    }

    private func drain() async {
        while appActive, let i = downloads.firstIndex(where: { $0.state == .queued }) {
            await perform(downloads[i].id)
        }
        updateIdleTimer()
    }

    private func update(_ id: String, _ f: (inout DownloadItem) -> Void) {
        guard let i = downloads.firstIndex(where: { $0.id == id }) else { return }
        f(&downloads[i])
    }

    private func finish(_ id: String, _ state: DownloadState) {
        update(id) { $0.state = state }
        if state == .done, let next = item(id)?.spec.companions {
            for c in next { enqueue(c) }
        }
        persist()
        updateIdleTimer()
        if state.isTerminal, let it = item(id) {
            let w = waiters.removeValue(forKey: id) ?? []
            for c in w { c.resume(returning: it) }
        }
    }

    private func removePart(_ s: DownloadSpec) {
        try? FileManager.default.removeItem(at: store.partURL(s))
        try? FileManager.default.removeItem(at: store.metaURL(s))
    }

    private func persist() {
        guard persistQueue else { return }
        let live = downloads.filter { !$0.state.isTerminal }.map(\.spec)
        do {
            if live.isEmpty { try? FileManager.default.removeItem(at: store.queueURL); return }
            try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
            try JSONEncoder().encode(live).write(to: store.queueURL, options: .atomic)
        } catch { logger.warning("persist queue failed: \(error.localizedDescription)") }
    }

    private func updateIdleTimer() {
        let busy = downloads.contains { [.preflight, .downloading, .verifying].contains($0.state) || ($0.state == .queued && appActive) }
        setIdleTimerDisabled(busy)
    }

    // MARK: One download

    private func perform(_ id: String) async {
        guard let it = item(id) else { return }
        let spec = it.spec
        guard let url = spec.resolveURL, store.isValid(spec) else {
            finish(id, .failed(.invalidSpec(spec.id))); return
        }
        guard let want = spec.sha256, want.count == 64 else {
            logger.error("refuse id=\(id): no sha256"); finish(id, .failed(.noChecksum)); return
        }
        let final = store.finalURL(spec)
        let part = store.partURL(spec)
        let meta = store.metaURL(spec)
        do { try store.prepareDirectory(for: final) } catch {
            finish(id, .failed(.invalidSpec("cannot create folder: \(error.localizedDescription)"))); return
        }
        if store.size(of: final) == spec.size, spec.size > 0, FileManager.default.fileExists(atPath: final.path) {
            // Already installed: verify in place rather than downloading again.
            update(id) { $0.state = .verifying; $0.bytes = spec.size; $0.finalPath = store.relativePath(spec) }
            if let err = await Self.verify(file: final, expectedSize: spec.size, expectedSHA: want, precomputed: nil, kind: spec.kind) {
                logger.warning("existing file failed verify (\(err.code)); replacing"); try? FileManager.default.removeItem(at: final)
            } else {
                logger.info("already installed id=\(id)"); finish(id, .done); return
            }
        }

        // X01: no request starts without the gate (a download resumed at launch while offline ends as a clear failure).
        do { try NetworkGate.allow(.download) } catch {
            logger.warning("refused id=\(id): \(error.localizedDescription)")
            finish(id, .failed(.network(code: NSURLErrorNotConnectedToInternet, message: error.localizedDescription))); return
        }
        var restarts = 0
        while true {
            guard let cur = item(id), !cur.state.isTerminal else { return }
            update(id) { $0.state = .preflight; $0.attempts += 1 }
            let have = store.size(of: part)
            let need = Self.preflightNeed(size: spec.size, have: have, installBytes: spec.installBytes ?? 0)
            let free = freeForPreflight()
            let skip = item(id)?.skipPreflight ?? false
            if free < need && !skip {
                logger.warning("preflight id=\(id) need_mb=\(need / 1_048_576) free_mb=\(free / 1_048_576) -> diskFull (part kept)")
                finish(id, .failed(.diskFull(need: need, free: free))); return
            }
            logger.info("preflight id=\(id) need_mb=\(need / 1_048_576) free_mb=\(free / 1_048_576) part=\(have)\(skip ? " skipped" : " ok")")

            guard appActive else {
                logger.info("paused id=\(id) (app inactive before start)"); update(id) { $0.state = .paused }; persist(); updateIdleTimer(); return
            }
            let transfer = DownloadTransfer(url: url, part: part, meta: meta, expected: spec.size, token: tokenProvider(),
                                            reserveBytes: Self.reserveBytes, reserveCheckBytes: reserveCheckBytes, freeBytes: freeRaw, sessionConfig: sessionConfig)
            active = (id, transfer)
            userStops[id] = nil
            update(id) { $0.state = .downloading; $0.bytes = have; if have > 0 { $0.resumedFromBytes = have } }
            updateIdleTimer()
            let t0 = ContinuousClock.now
            let cpu0 = Self.cpuSeconds()
            let ticker = Task { [weak self] in
                var lastBytes = have; var lastT = ContinuousClock.now; var speed = 0.0
                while !Task.isCancelled {
                    try? await Task.sleep(for: self?.progressInterval ?? .milliseconds(800))
                    guard let self else { return }
                    let s = transfer.snapshot()
                    let now = ContinuousClock.now
                    let dt = Double((now - lastT).components.seconds) + Double((now - lastT).components.attoseconds) / 1e18
                    if dt > 0 { let inst = Double(s.bytes - lastBytes) / dt; speed = speed == 0 ? inst : speed * 0.6 + inst * 0.4 }
                    lastBytes = s.bytes; lastT = now
                    self.update(id) {
                        $0.bytes = s.bytes; $0.total = s.total; $0.speedBps = speed; $0.resumedFromBytes = s.resumedFrom
                        $0.etaSeconds = speed > 1 ? Double(max(0, s.total - s.bytes)) / speed : nil
                    }
                }
            }
            let outcome: DownloadTransfer.Outcome
            do {
                outcome = try await transfer.run()
                ticker.cancel(); active = nil
            } catch let e as DownloadError {
                ticker.cancel(); active = nil
                let size = store.size(of: part)
                update(id) { $0.bytes = size }
                logger.warning("transfer failed id=\(id) error=\(e.code) part=\(size)")
                if userStops[id] == .pause {
                    userStops[id] = nil
                    if appActive { logger.info("pause overtaken by active: resuming id=\(id)"); update(id) { $0.state = .queued }; continue }
                    update(id) { $0.state = .paused }; persist(); updateIdleTimer(); return
                }
                switch e {
                case .urlExpired where restarts < 3:
                    restarts += 1; logger.info("link expired: refreshing URL and resuming (\(restarts))"); continue
                case .rangeRejected where restarts < 2:
                    restarts += 1; removePart(spec); logger.info("range rejected: restarting from zero"); continue
                case .sizeMismatch:
                    removePart(spec); finish(id, .failed(e)); return
                case .html:
                    removePart(spec); finish(id, .failed(e)); return
                default:
                    if e.isTransient, (item(id)?.attempts ?? 0) < Self.maxAttempts, appActive, userStops[id] == nil {
                        let n = item(id)?.attempts ?? 1
                        logger.info("transient \(e.description); retry \(n) from part=\(size)")
                        try? await Task.sleep(for: retryDelay(n))
                        if userStops[id] == nil { continue }
                    }
                    finish(id, .failed(e)); return
                }
            } catch {
                ticker.cancel(); active = nil
                finish(id, .failed(.invalidSpec(error.localizedDescription))); return
            }

            if !outcome.completed {
                update(id) { $0.bytes = outcome.bytesOnDisk; $0.resumedFromBytes = outcome.resumedFrom }
                if userStops[id] == .cancel {
                    userStops[id] = nil
                    let keep = keepPartialOnCancel.remove(id) != nil
                    if !keep { removePart(spec) }
                    logger.info("cancel id=\(id) bytes=\(outcome.bytesOnDisk) keepPartial=\(keep)")
                    finish(id, .cancelled); return
                }
                userStops[id] = nil
                if appActive {
                    // The app became active again before the paused transfer unwound (e.g. launch inactive -> active): go on.
                    logger.info("pause overtaken by active: resuming id=\(id) bytes=\(outcome.bytesOnDisk)")
                    update(id) { $0.state = .queued; $0.speedBps = 0 }
                    continue
                }
                logger.info("paused id=\(id) bytes=\(outcome.bytesOnDisk)")
                update(id) { $0.state = .paused; $0.speedBps = 0 }
                persist(); updateIdleTimer()
                return
            }

            // Verify (the hash was streamed while writing), then atomic move.
            update(id) { $0.state = .verifying; $0.bytes = outcome.bytesOnDisk; $0.resumedFromBytes = outcome.resumedFrom }
            if let err = await Self.verify(file: part, expectedSize: spec.size, expectedSHA: want, precomputed: outcome.sha256, kind: spec.kind) {
                logger.error("verify failed id=\(id) error=\(err.code); part removed")
                removePart(spec); finish(id, .failed(err)); return
            }
            do {
                if rename(part.path, final.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                ModelFileStore.excludeFromBackup(final)
                try? FileManager.default.removeItem(at: meta)
            } catch {
                finish(id, .failed(.invalidSpec("move failed: \(error.localizedDescription)"))); return
            }
            let ms = Double((ContinuousClock.now - t0).components.seconds) * 1000 + Double((ContinuousClock.now - t0).components.attoseconds) / 1e15
            let moved = Double(outcome.bytesOnDisk - outcome.resumedFrom)
            let wall = max(ms / 1000, 0.001)
            let mbps = moved / 1_048_576 / wall
            let cpu = (Self.cpuSeconds() - cpu0) / wall * 100
            update(id) {
                $0.finalPath = store.relativePath(spec)
                $0.elapsedMs = ms; $0.avgMBps = mbps; $0.cpuPercent = cpu; $0.speedBps = 0; $0.etaSeconds = 0
            }
            logger.info("verify gguf=ok size=ok sha256=ok id=\(id)")
            logger.info("done ms=\(Int(ms)) bytes=\(outcome.bytesOnDisk) resumed_from=\(outcome.resumedFrom) mbps=\(String(format: "%.1f", mbps)) cpu_pct=\(String(format: "%.0f", cpu))")
            finish(id, .done)
            return
        }
    }

    /// The space a download needs: what is left to fetch plus a tenth, 200 MB, and (a pack) its install copy. A figure too large for an Int64 (a damaged
    /// or hostile catalog entry) saturates, so the free-space check refuses it instead of the arithmetic trapping.
    nonisolated static func preflightNeed(size: Int64, have: Int64, installBytes: Int64) -> Int64 {
        let d = max(0, Double(size) - Double(have)) * 1.1 + 200 * 1_048_576 + Double(max(0, installBytes))
        return d >= 9.0e18 ? Int64.max : Int64(d)
    }

    /// The first bytes of a SQLite file: what a pack file starts with, in place of a model's `GGUF`.
    nonisolated static let sqliteMagic = Data("SQLite format 3\0".utf8)

    /// Validates a finished file: size within 0.1% of the expected size, `GGUF` magic (a pack: the SQLite header), sha256 (streamed
    /// again when the transfer did not produce one). Returns nil when everything holds.
    nonisolated static func verify(file: URL, expectedSize: Int64, expectedSHA: String, precomputed: String?, kind: DownloadKind? = nil) async -> DownloadError? {
        await Task.detached { () -> DownloadError? in
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if expectedSize > 0, Double(abs(size - expectedSize)) > Double(expectedSize) * 0.001 { return .sizeMismatch(got: size, expected: expectedSize) }
            guard let h = try? FileHandle(forReadingFrom: file) else { return .invalidSpec("cannot read file") }
            let want = kind == .pack ? sqliteMagic : Data("GGUF".utf8)
            let magic = (try? h.read(upToCount: want.count)) ?? Data()
            try? h.close()
            guard magic == want else { return .badMagic }
            var sha = precomputed
            if sha == nil, let (hasher, _) = try? DownloadTransfer.hashFile(file) { sha = DownloadTransfer.hex(hasher.finalize()) }
            guard sha?.lowercased() == expectedSHA.lowercased() else { return .hashMismatch }
            return nil
        }.value
    }

    nonisolated static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }
}
