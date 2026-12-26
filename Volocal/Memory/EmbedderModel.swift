import Foundation
import UIKit

private let logger = VLog.logger("embed")

/// The search model file and its state on this device (context plan 4.9). It is not a chat model: it never appears
/// in the Brain list and is fetched in the background once the three core models are there.
@MainActor
final class EmbedderModel: ObservableObject {
    static let shared = EmbedderModel()

    nonisolated static let repo = "CompendiumLabs/bge-small-en-v1.5-gguf"
    nonisolated static let file = "bge-small-en-v1.5-q8_0.gguf"
    nonisolated static let sizeBytes: Int64 = 36_806_944
    nonisolated static let sha256 = "ec38e8da142596baa913124ae50550de284b6916bf59577ef2f0cb9660c2f514"
    /// Stored with every vector; vectors of another model are ignored by search.
    nonisolated static let modelID = "bge-small-en-v1.5-q8_0"
    nonisolated static let dims = 384
    /// bge v1.5: only the query gets this instruction.
    nonisolated static let queryPrefix = "Represent this sentence for searching relevant passages: "
    /// Two CPU threads, so STT and TTS keep theirs.
    nonisolated static let threads = 2
    /// What the loaded model is expected to add to the app's memory until a load has been measured.
    nonisolated static let defaultResidentBytes: UInt64 = 60 * 1_048_576

    nonisolated static var spec: DownloadSpec {
        DownloadSpec(repo: repo, file: file, size: sizeBytes, sha256: sha256, url: nil, companions: nil)
    }

    /// True for the search model's file, wherever it sits under the models directory.
    nonisolated static func isEmbedderFile(_ relativePath: String) -> Bool {
        (relativePath as NSString).lastPathComponent.caseInsensitiveCompare(file) == .orderedSame
    }

    enum State: Equatable {
        case notDownloaded, downloading, ready
        case failed(String)

        var label: String {
            switch self {
            case .notDownloaded: return "notDownloaded"
            case .downloading: return "downloading"
            case .ready: return "ready"
            case .failed: return "failed"
            }
        }
    }

    @Published private(set) var state: State = .notDownloaded
    /// Loaded right now (mirrors `MemoryEmbedder`).
    @Published private(set) var isLoaded = false
    /// Growth of the app's memory measured at the last load (0 = never loaded in this install).
    private(set) var measuredResidentBytes: UInt64
    private let defaults: UserDefaults
    /// A memory warning freed the model: it is loaded again only when there is work for it.
    private(set) var freedByMemoryWarning = false
    /// Why the model was last freed (state JSON).
    private(set) var lastRelease = ""
    private(set) var downloadAttempts = 0

    private let files: ModelFileStore
    private let embedder: MemoryEmbedder
    private let downloader: () -> ModelDownloader
    private let gate: () throws -> Void
    /// A model shown in a fixed state (tests of the Memory tab): the disk is not looked at.
    private let fixed: Bool
    private var observers: [NSObjectProtocol] = []
    private var freeing: Task<Void, Never>?
    private var loading: Task<Bool, Never>?
    /// A release that arrived while the model was being loaded: it is freed as soon as that load ends.
    private var releaseAfterLoad: String?
    /// Called when the model became available or was freed, so idle work looks again.
    var onChange: (() -> Void)?

    init(files: ModelFileStore = .shared, embedder: MemoryEmbedder = .shared, observe: Bool = true,
         downloader: @escaping @MainActor () -> ModelDownloader = { .shared },
         gate: @escaping () throws -> Void = { try NetworkGate.allow(.download) }, state fixed: State? = nil,
         defaults: UserDefaults = .standard) {
        self.defaults = defaults
        measuredResidentBytes = UInt64(max(0, defaults.integer(forKey: "embedder.residentBytes")))
        self.files = files
        self.embedder = embedder
        self.downloader = downloader
        self.gate = gate
        self.fixed = fixed != nil
        if let fixed { state = fixed } else { refresh() }
        guard observe else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release(reason: "memory-warning") }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release(reason: "background") }
        })
    }

    var fileURL: URL { files.finalURL(repo: Self.repo, file: Self.file) }
    /// Path of the verified file, nil when it is not on this device.
    var path: String? { state == .ready ? fileURL.path : nil }

    /// What loading the model would add to the app's memory.
    var residentBytes: UInt64 { measuredResidentBytes > 0 ? measuredResidentBytes : Self.defaultResidentBytes }
    /// Counted by the fit check for a chat model: the search model's memory when it is on this device and not loaded
    /// yet (once loaded it is part of the measured footprint).
    var reserveBytes: UInt64 { state == .ready && !isLoaded ? residentBytes : 0 }

    /// True when the model can be loaded now without taking the app past the "tight" memory line. When it cannot,
    /// search answers from full text.
    var fitsNow: Bool {
        isLoaded || ModelFit.classify(projectedBytes: MemoryBudget.footprint() + residentBytes, ceilingBytes: MemoryBudget.ceiling()) != .wontFit
    }

    func refresh() {
        if fixed { return }
        if case .downloading = state { return }
        let onDisk = files.size(of: fileURL) == Self.sizeBytes
        if onDisk { state = .ready } else if state == .ready { state = .notDownloaded }
    }

    /// Fetches the file with the app's downloader (sha256 verified). One attempt per call: a failure, or a closed
    /// network gate, leaves the model not downloaded and nothing retries on its own.
    func download() async {
        refresh()
        guard state != .ready, state != .downloading else { return }
        do { try gate() } catch {
            logger.info("[embed] download not attempted: \(error.localizedDescription)")
            state = .notDownloaded
            return
        }
        downloadAttempts += 1
        state = .downloading
        let dl = downloader()
        dl.enqueue(Self.spec)
        let item = await dl.wait(id: Self.spec.id)
        if item?.state == .done {
            state = .ready
            logger.info("[embed] downloaded bytes=\(Self.sizeBytes)")
            NotificationCenter.default.post(name: .modelFilesChanged, object: nil)
            onChange?()
        } else {
            let why = item?.error?.description ?? item?.state.label ?? "unknown"
            state = .failed(why)
            logger.error("[embed] download failed: \(why)")
        }
    }

    /// Loads the model when it is on this device and there is room for it. Returns whether it is loaded.
    @discardableResult
    func loadIfPossible() async -> Bool {
        if let loading { return await loading.value }
        let task = Task { await load() }
        loading = task
        let ok = await task.value
        loading = nil
        if let reason = releaseAfterLoad {
            releaseAfterLoad = nil
            release(reason: reason)
            return false
        }
        return ok
    }

    private func load() async -> Bool {
        await freeing?.value
        if isLoaded { return true }
        guard let path, fitsNow else { return false }
        do {
            try await embedder.load(path: path)
            embedder.wanted.set(false)
            let bytes = await embedder.residentBytes
            if bytes > 0 { measuredResidentBytes = bytes; defaults.set(Int(bytes), forKey: "embedder.residentBytes") }
            isLoaded = true
            freedByMemoryWarning = false
            return true
        } catch {
            logger.error("[embed] load failed: \(String(describing: error))")
            return false
        }
    }

    /// Frees the loaded model (memory warning, background, harness).
    func release(reason: String) {
        if reason == "memory-warning" { freedByMemoryWarning = true }
        embedder.abort.stopRun()
        if loading != nil { releaseAfterLoad = reason }
        guard isLoaded else { return }
        isLoaded = false
        lastRelease = reason
        logger.info("[embed] release reason=\(reason)")
        let previous = freeing
        freeing = Task { [embedder] in
            await previous?.value
            await embedder.free()
        }
        onChange?()
    }

    /// A chat model is about to load: the search model is freed first, so the chat model is measured and fitted
    /// without it. It is loaded again in the next break when there is room beside the new model.
    func giveWay() async {
        _ = await loading?.value   // a load that had started finishes first, so it is freed too
        release(reason: "chat-load")
        await freeing?.value
    }

    /// A heavier chat model was loaded next to the search model and the app is past the "tight" line: it gives way.
    func yieldIfTight() {
        guard isLoaded, ModelFit.classify(projectedBytes: MemoryBudget.footprint(), ceilingBytes: MemoryBudget.ceiling()) == .wontFit else { return }
        release(reason: "no-room")
    }

    /// The chat model about to load would leave no room for the search model: search then answers from full text.
    func fits(beside projectedBytes: UInt64, ceilingBytes: UInt64) -> Bool {
        ModelFit.classify(projectedBytes: projectedBytes + residentBytes, ceilingBytes: ceilingBytes) != .wontFit
    }

    /// Deletes the file (Settings → Memory → Remove): search then answers from full text.
    func remove() async {
        release(reason: "removed")
        await freeing?.value
        try? FileManager.default.removeItem(at: fileURL)
        state = .notDownloaded
        NotificationCenter.default.post(name: .modelFilesChanged, object: nil)
    }

    var snapshot: [String: Any] {
        var d: [String: Any] = ["state": state.label, "loaded": isLoaded, "file": Self.file, "repo": Self.repo, "sizeBytes": Self.sizeBytes,
                                "reserveMB": MemoryBudget.mb(reserveBytes), "residentMB": MemoryBudget.mb(residentBytes),
                                "measured": measuredResidentBytes > 0, "fitsNow": fitsNow, "freedByMemoryWarning": freedByMemoryWarning, "lastRelease": lastRelease,
                                "downloadAttempts": downloadAttempts]
        if case .failed(let why) = state { d["error"] = why }
        return d
    }
}
