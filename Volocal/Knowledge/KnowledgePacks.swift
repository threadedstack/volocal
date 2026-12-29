import Combine
import Foundation

private let logger = VLog.logger("knowledge")

/// One entry of `packs.json` (section 4 of the knowledge plan). The catalog is downloaded data: every field is checked before it is used.
struct CatalogPack: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let articles: Int
    let downloadBytes: Int64
    let installedBytes: Int64
    let sha256: String
    let formatVersion: Int
    let modelName: String
    let modelVersion: String
    let vectorSize: Int
    let dataDate: String
    let url: URL

    /// The fields are what a download can safely be built from: a plain file name, a hex checksum, an https address, sizes above zero.
    var isWellFormed: Bool {
        ModelFileStore.validPackFile(id + ".vkp") && !title.isEmpty && articles > 0 && downloadBytes > 0 && installedBytes > 0
            && sha256.count == 64 && sha256.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
            && url.scheme == "https" && url.host != nil
    }

    /// Why the app cannot use this pack (nil = it can): the four values must be the app's own search model's (section 4).
    var unusableReason: String? {
        if formatVersion != KnowledgePackMeta.formatVersion { return "Made in another pack format" }
        if modelName != EmbedderModel.modelID || modelVersion != EmbedderModel.sha256 { return "Made with another search model" }
        if vectorSize != EmbedderModel.dims { return "Made with another vector size" }
        return nil
    }
}

/// `packs.json`: `{"format": 1, "packs": [...]}`. An entry that is malformed is left out, the others are kept.
struct PackCatalog: Equatable, Sendable {
    var packs: [CatalogPack]

    static func parse(_ data: Data) throws -> PackCatalog {
        struct Box: Decodable {
            let pack: CatalogPack?
            init(from decoder: Decoder) throws { pack = try? CatalogPack(from: decoder) }
        }
        struct File: Decodable { let format: Int; let packs: [Box] }
        let file = try JSONDecoder().decode(File.self, from: data)
        guard file.format == KnowledgePackMeta.formatVersion else { throw KnowledgePacks.CatalogError.format(file.format) }
        var seen = Set<String>()
        let packs = file.packs.compactMap(\.pack).filter { $0.isWellFormed && seen.insert($0.id).inserted }
        return PackCatalog(packs: packs)
    }
}

/// The catalog, the downloads, and the installs and removals of the knowledge packs, as the Knowledge tab shows them (section 4 and 7).
///
/// A download is the app's own `ModelDownloader` (resume, sha256, free-space check, network gate) with a file of kind `pack`; when it is done the
/// pack file goes to the store's install (`KnowledgeStore`), which deletes the file. A pack file that a kill left in the packs directory is installed
/// at the next start. Pack files are untrusted data: the store checks the file before it copies a row.
@MainActor
final class KnowledgePacks: ObservableObject {
    static let shared = KnowledgePacks()

    /// The catalog file, in the packs repo.
    nonisolated static let catalogURL = URL(string: "https://raw.githubusercontent.com/threadedstack/volocal-knowledge/main/packs.json")!
    /// The pack the first-launch screen offers.
    nonisolated static let generalID = "general"
    /// Where a pack's article list is, for the credits.
    nonisolated static func articleListURL(_ id: String) -> URL {
        URL(string: "https://github.com/threadedstack/volocal-knowledge/blob/main/articles/\(id).txt")!
    }

    enum CatalogError: Error, Equatable, LocalizedError {
        case format(Int)
        case http(Int)
        var errorDescription: String? {
            switch self {
            case .format(let f): return "The pack list is in format \(f), which this app does not read."
            case .http(let s): return "The pack list could not be read (HTTP \(s))."
            }
        }
    }

    enum CatalogState: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    /// What a pack is doing now. A pack with no phase is idle: installed or not.
    enum Phase: Equatable {
        case queued
        case downloading(Double)
        case verifying
        case installing(Double)
        case removing
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .failed: return false
            default: return true
            }
        }
        /// 0...1 when the phase has a measure.
        var fraction: Double? {
            switch self {
            case .downloading(let p), .installing(let p): return p
            default: return nil
            }
        }
    }

    /// One row of the list.
    struct Row: Identifiable, Equatable {
        var id: String
        var title: String
        var articles: Int
        var downloadBytes: Int64
        var installedBytes: Int64
        var dataDate: String
        /// nil = the app can use it; else why not (a pack that would be refused cannot be downloaded).
        var unusable: String?
        var installed: Bool
        /// A row of the packs table in any state (ready, or an install or removal not finished): never offered for download.
        var inStore = false
        var phase: Phase?
    }

    @Published private(set) var catalog: [CatalogPack] = []
    @Published private(set) var catalogState: CatalogState = .idle
    @Published private(set) var installed: [InstalledKnowledgePack] = []
    @Published private(set) var phases: [String: Phase] = [:]
    /// The text above the list: only the packs whose title contains it are shown.
    @Published var filter = ""

    let store: TimelineStore
    let downloader: ModelDownloader
    private let fetch: @Sendable (URL) async throws -> Data
    private var bag: AnyCancellable?
    private var installTasks: [String: Task<Void, Never>] = [:]
    /// A screen test's state: nothing is read from the store or the network over it.
    private var seeded = false
    private let settings: SettingsStore

    init(store: TimelineStore = KnowledgeLive.store, downloader: ModelDownloader = .shared, settings: SettingsStore = .shared,
         fetch: @escaping @Sendable (URL) async throws -> Data = KnowledgePacks.liveFetch) {
        self.store = store
        self.downloader = downloader
        self.settings = settings
        self.fetch = fetch
    }

    nonisolated static let liveFetch: @Sendable (URL) async throws -> Data = { url in
        var r = URLRequest(url: url)
        r.setValue("Volocal/1.0", forHTTPHeaderField: "User-Agent")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: r)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw CatalogError.http(http.statusCode) }
        return data
    }

    /// Puts the screen in a given state without a network or a store (tests of the screen).
    func seedForTests(catalog: [CatalogPack], installed: [InstalledKnowledgePack] = [], phases: [String: Phase] = [:], state: CatalogState = .loaded) {
        seeded = true
        self.catalog = catalog
        self.installed = installed
        self.phases = phases
        catalogState = state
    }

    // MARK: Rows

    /// The list: the catalog's packs in its order (General first), then installed packs the catalog does not have. Without a catalog (offline) it is the
    /// phone's own installed packs.
    var rows: [Row] {
        let have = Dictionary(installed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Row] = catalog.map { c in
            Row(id: c.id, title: c.title, articles: c.articles, downloadBytes: c.downloadBytes, installedBytes: c.installedBytes, dataDate: c.dataDate,
                unusable: have[c.id] == nil ? c.unusableReason : nil, installed: have[c.id]?.isReady == true, inStore: have[c.id] != nil, phase: phases[c.id])
        }
        let listed = Set(catalog.map(\.id))
        out += installed.filter { !listed.contains($0.id) }.map { p in
            Row(id: p.id, title: p.title, articles: p.articles, downloadBytes: p.downloadBytes, installedBytes: p.installedBytes, dataDate: p.dataDate,
                unusable: nil, installed: p.isReady, inStore: true, phase: phases[p.id])
        }
        return out
    }

    /// The rows whose title contains the filter text (any case); with no text, all of them.
    var visibleRows: [Row] { Self.filtered(rows, by: filter) }

    nonisolated static func filtered(_ rows: [Row], by text: String) -> [Row] {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? rows : rows.filter { $0.title.localizedCaseInsensitiveContains(t) }
    }

    nonisolated static func sizeText(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    // MARK: Start, catalog, installed

    /// Opens the store (finishing what a kill left half done), reads the installed packs, installs a pack file that a kill left behind, and starts
    /// watching the downloads. Safe to call again.
    func start() async {
        guard !seeded else { return }
        if bag == nil {
            bag = downloader.$downloads.sink { [weak self] items in
                MainActor.assumeIsolated { self?.apply(items) }
            }
        }
        await refreshInstalled()
        adoptDownloadedFiles()
    }

    private func openStore() async throws {
        guard !(await store.isOpen) else { return }
        if store === KnowledgeLive.store { try await KnowledgeLive.open(); return }
        try await store.open()
        try await store.cleanUpInterruptedPacks()
    }

    func refreshInstalled() async {
        do {
            try await openStore()
            installed = try await store.installedPacks()
        } catch {
            logger.error("[knowledge] cannot read the installed packs: \(String(describing: error))")
        }
    }

    /// Reads `packs.json`. Offline, or on any failure, the list stays the phone's own installed packs and the state says why.
    func refreshCatalog() async {
        guard catalogState != .loading, !seeded else { return }
        catalogState = .loading
        do {
            try NetworkGate.allow(.download)
            let data = try await fetch(Self.catalogURL)
            catalog = try PackCatalog.parse(data).packs
            catalogState = .loaded
            logger.info("[knowledge] catalog packs=\(catalog.count)")
        } catch {
            catalogState = .failed(error.localizedDescription)
            logger.warning("[knowledge] catalog not read: \(error.localizedDescription)")
        }
    }

    // MARK: Download and install

    /// Downloads a pack and installs it. Refused (nothing starts) for a pack that is not in the catalog, that the app cannot use, that is installed,
    /// or that is already busy.
    func download(_ id: String) {
        guard let c = catalog.first(where: { $0.id == id }), c.unusableReason == nil,
              !installed.contains(where: { $0.id == id }), !(phases[id]?.isBusy ?? false) else { return }
        let spec = DownloadSpec(repo: "knowledge", file: id + ".vkp", size: c.downloadBytes, sha256: c.sha256, url: c.url, companions: nil,
                                kind: .pack, installBytes: c.installedBytes)
        phases[id] = .queued
        downloader.enqueue(spec)
    }

    /// Stops a download or an install that is running; the pack file of a stopped install is deleted.
    func cancel(_ id: String) {
        downloader.cancel(id: "knowledge/\(id).vkp")
        installTasks[id]?.cancel()
        if case .failed = phases[id] { phases[id] = nil }
    }

    func remove(_ id: String) {
        guard installed.contains(where: { $0.id == id }), phases[id] != .removing else { return }
        phases[id] = .removing
        Task {
            do {
                try await store.removePack(id: id)
                phases[id] = nil
            } catch {
                phases[id] = .failed(error.localizedDescription)
                logger.error("[knowledge] remove \(id) failed: \(String(describing: error))")
            }
            await refreshInstalled()
        }
    }

    /// The downloader's rows of pack files become the packs' phases; a finished one starts its install.
    private func apply(_ items: [DownloadItem]) {
        for it in items where it.spec.isPack {
            let id = String(it.spec.file.dropLast(4))
            if installTasks[id] != nil { continue }
            switch it.state {
            case .queued, .preflight, .paused: phases[id] = .queued
            case .downloading: phases[id] = .downloading(it.progress)
            case .verifying: phases[id] = .verifying
            case .failed(let e): phases[id] = .failed(e.description)
            case .cancelled:
                if case .failed = phases[id] {} else { phases[id] = nil }
                if id == Self.generalID, settings.knowledgeOffer == .on { settings.knowledgeOffer = .off }
            case .done:
                guard FileManager.default.fileExists(atPath: downloader.store.finalURL(it.spec).path) else { continue }
                install(id, file: downloader.store.finalURL(it.spec))
            }
        }
    }

    /// A pack file in the packs directory that no install took (the app was killed after the download, before the install ended).
    private func adoptDownloadedFiles() {
        let dir = downloader.store.packsDirectory
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where ModelFileStore.validPackFile(name) {
            let id = String(name.dropLast(4))
            guard installTasks[id] == nil else { continue }
            if installed.contains(where: { $0.id == id }) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)); continue }
            install(id, file: dir.appendingPathComponent(name))
        }
    }

    private func install(_ id: String, file: URL) {
        guard installTasks[id] == nil else { return }
        phases[id] = .installing(0)
        installTasks[id] = Task { [store] in
            defer { installTasks[id] = nil }
            do {
                try await openStore()
                // A pack that is already installed is never installed over itself (a kill after the install committed leaves its file behind).
                await refreshInstalled()
                if installed.contains(where: { $0.id == id }) {
                    phases[id] = nil
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                let pack = try await store.installPack(file: file) { [weak self] p in
                    Task { @MainActor in self?.setInstalling(id, p) }
                }
                phases[id] = nil
                await refreshInstalled()
                if id == Self.generalID, settings.knowledgeOffer == .on { settings.knowledgeOffer = .finished }
                logger.info("[knowledge] pack \(pack.id) ready")
            } catch is CancellationError {
                phases[id] = nil
                try? FileManager.default.removeItem(at: file)
            } catch {
                phases[id] = .failed(String(describing: error))
                try? FileManager.default.removeItem(at: file)
                logger.error("[knowledge] install of \(id) failed: \(String(describing: error))")
            }
        }
    }

    /// Install progress; it never replaces a phase the install has left (a late call after the end or a cancel).
    private func setInstalling(_ id: String, _ p: Double) {
        if case .installing = phases[id] { phases[id] = .installing(p) }
    }

    // MARK: First launch

    /// Starts the packs (section 4), then the first-launch offer: once the required models are on the phone, General is downloaded in the background
    /// when the switch on the first-launch screen is on. Nothing here waits for the conversation and nothing here shows an error: a failure leaves
    /// the offer standing for the next start, and the tab shows the pack.
    func runFirstLaunchOffer() async {
        await start()
        guard settings.knowledgeOffer == .on else { return }
        if installed.contains(where: { $0.id == Self.generalID && $0.isReady }) { settings.knowledgeOffer = .finished; return }
        if catalogState != .loaded { await refreshCatalog() }
        download(Self.generalID)
    }
}
