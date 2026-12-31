import SwiftUI
import Combine

private let logger = VLog.logger("ui")

/// Posted whenever the live LLM's sampling, context parameters, template or thinking mode change (from the Brain tab,
/// the harness or a persona), so the Brain screen shows what is really in force.
enum BrainChange {
    static let name = Notification.Name("volocal.brainChanged")
    static func post() { NotificationCenter.default.post(name: name, object: nil) }
}

/// Which screen of the Brain tab is showing (the model manager and Hugging Face search are inline pages so the harness can
/// drive them with plain control ids).
enum BrainPage: String, Sendable { case main, models, hf }

/// A model's memory verdict at one n_ctx: the D05 estimate classified against the budget.
struct BrainFit: Equatable {
    let fit: ModelFit
    let needMB: Double
    let headroomMB: Double

    var label: String {
        switch fit {
        case .fits: return "fits"
        case .tight: return "tight"
        case .wontFit: return "won't fit"
        }
    }
    var color: Color {
        switch fit {
        case .fits: return .green
        case .tight: return .orange
        case .wontFit: return .red
        }
    }
}

/// One sampling parameter on the Brain tab (key = `SamplingParams` JSON key, range from `SamplingParams.ranges`).
struct SamplingField: Identifiable {
    let key: String
    let title: String
    let decimals: Int
    var id: String { key }

    static let all: [SamplingField] = [
        .init(key: "temperature", title: "Temperature", decimals: 2),
        .init(key: "topK", title: "Top K", decimals: 0),
        .init(key: "topP", title: "Top P", decimals: 2),
        .init(key: "minP", title: "Min P", decimals: 2),
        .init(key: "typicalP", title: "Typical P", decimals: 2),
        .init(key: "penaltyRepeat", title: "Repeat penalty", decimals: 2),
        .init(key: "penaltyLastN", title: "Penalty window (tokens)", decimals: 0),
        .init(key: "penaltyFreq", title: "Frequency penalty", decimals: 2),
        .init(key: "penaltyPresent", title: "Presence penalty", decimals: 2),
        .init(key: "mirostat", title: "Mirostat (0 off, 1, 2)", decimals: 0),
        .init(key: "tau", title: "Mirostat tau", decimals: 1),
        .init(key: "eta", title: "Mirostat eta", decimals: 2),
        .init(key: "maxTokens", title: "Max reply tokens", decimals: 0),
        .init(key: "thinkBudget", title: "Thinking budget (tokens)", decimals: 0),
    ]
}

/// S02: everything the Brain tab does. Owns no model data of its own: reads and writes `SettingsStore`, `LocalModelStore`,
/// `ModelDownloader`, `HFClient` and the live `LLMManager`, so the UI, the harness and a persona all see one state.
@MainActor
final class BrainSettingsModel: ObservableObject {
    static let shared = BrainSettingsModel()

    let settings: SettingsStore
    let store: LocalModelStore
    let downloader: ModelDownloader
    let catalog: ModelCatalog
    private let hf: HFClient
    private let llmProvider: @MainActor () -> LLMManager?
    private let selector: ModelSelector

    @Published var page: BrainPage = .main
    @Published private(set) var tick = 0
    /// Section the Brain tab should scroll to (set by the harness; the view clears it).
    @Published var scrollTarget: String?
    static let sectionIDs = ["mode", "model", "context", "sampling", "template"]
    @Published private(set) var message: String?
    @Published private(set) var messageIsError = false
    /// File name of the model being loaded by "Use", nil when idle.
    @Published private(set) var activating: String?

    // Hugging Face search
    @Published var query = "" { didSet { if query != oldValue { scheduleSearch() } } }
    @Published private(set) var hfResults: [HFModelSummary] = []
    @Published private(set) var hfSearching = false
    @Published private(set) var hfError: String?
    @Published private(set) var hfNext: URL?
    @Published private(set) var hfRepo: String?
    @Published private(set) var hfFiles: [HFFile] = []
    @Published private(set) var hfFilesLoading = false
    /// V01: the open repo's projector files (`mmproj` GGUFs); a model downloaded from it is paired with the default one.
    private(set) var hfProjectors: [HFFile] = []
    private var searchTask: Task<Void, Never>?
    private var searchSeq = 0

    /// Tests host the download rows without a network: these replace the downloader's list.
    var testDownloads: [DownloadItem]?

    private var fitCache: [String: BrainFit] = [:]
    private var bag = Set<AnyCancellable>()
    private weak var boundLLM: LLMManager?

    init(settings: SettingsStore = .shared, store: LocalModelStore = .shared, downloader: ModelDownloader = .shared,
         catalog: ModelCatalog = .bundled, hf: HFClient = .shared, llm: @escaping @MainActor () -> LLMManager? = { PersonaStore.shared.llm},
         selector: ModelSelector = .shared) {
        self.selector = selector
        self.settings = settings; self.store = store; self.downloader = downloader; self.catalog = catalog; self.hf = hf
        self.llmProvider = llm
        for name in [BrainChange.name, Notification.Name.modelFilesChanged] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.changed() } }
                .store(in: &bag)
        }
        store.$records.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.changed() } }.store(in: &bag)
    }

    var llm: LLMManager? {
        let l = llmProvider()
        if l !== boundLLM {
            boundLLM = l
            l?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in MainActor.assumeIsolated { self?.changed() } }.store(in: &bag)
        }
        return l
    }

    private func changed() {
        fitCache.removeAll()
        tick &+= 1
    }

    /// The live budget of the path that answers (context plan 4.1), shown as one read-only line under the context size.
    @Published private(set) var budget: BudgetReport?
    private var budgetSeq = 0

    func refreshBudget() async {
        guard let llm else { return }
        budgetSeq += 1
        let seq = budgetSeq
        let report = await llm.budgetReport(settings: settings)
        if seq == budgetSeq { budget = report }
    }

    /// The line itself: `n`, the terms, and `h` of `H`; says where the window came from when it is not the local one.
    var budgetLine: String {
        guard let b = budget else { return "Budget: not measured yet" }
        let source = b.path == "remote" ? " (remote window: \(b.source.rawValue))" : ""
        return "Budget: " + b.budget.line + source + (b.measured ? "" : ", estimated until the model is loaded")
    }

    private func say(_ s: String?, error: Bool = false) {
        message = s
        messageIsError = error
    }

    func clearMessage() { say(nil) }

    // MARK: Mode

    static func modeID(_ m: LLMMode) -> String {
        switch m {
        case .localOnly: return "localOnly"
        case .remotePreferredWithLocalFallback: return "remotePreferred"
        case .remoteOnly: return "remoteOnly"
        case .perception: return "perception"
        }
    }

    static func modeTitle(_ m: LLMMode) -> String {
        switch m {
        case .localOnly: return "Local only"
        case .remotePreferredWithLocalFallback: return "Remote preferred, local fallback"
        case .remoteOnly: return "Remote only"
        case .perception: return "Perception"
        }
    }

    func setMode(_ m: LLMMode) {
        guard settings.llm.mode != m else { return }
        settings.llm.mode = m
        logger.info("[ui] llm mode=\(Self.modeID(m))")
    }

    // MARK: Active model and context window

    var loadedFileName: String? { llm?.loadedModelID }
    var activeFileName: String {
        if let f = llm?.effectiveModelID, !f.isEmpty { return f }
        let a = settings.activeModelID
        return a.isEmpty ? catalog.defaultEntry.hfFilename : (a as NSString).lastPathComponent
    }

    func isActive(_ r: ModelRecord) -> Bool { r.fileName == activeFileName }

    var activeRecord: ModelRecord? { store.record(fileName: activeFileName) }
    var activeTitle: String { activeRecord?.displayName ?? catalog.entry(filename: activeFileName)?.displayName ?? activeFileName }
    var loadStateLabel: String {
        guard let s = llm?.loadState else { return "not started" }
        switch s {
        case .idle: return "unloaded"
        case .unloading: return "unloading"
        case .loading: return "loading"
        case .ready: return "ready"
        case .failed(let r): return "failed: \(r)"
        }
    }

    /// The context the active model runs with: the loaded one, else what its next load will use.
    var nCtx: Int {
        if let c = llm?.local.context { return c.contextSize }
        return contextPlan.effective
    }

    /// The user's context size for the active model (0 = automatic).
    var userNCtx: Int { settings.contextParams(forModelID: activeFileName)?.nCtx ?? 0 }
    /// What the active model gets when the user sets nothing: min(trained length, what fits in memory).
    var autoNCtx: Int { contextPlan.automatic }
    /// The longest context the active model was trained for (0 = the file does not say).
    var trainedNCtx: Int { contextPlan.trained }

    private var contextPlan: (automatic: Int, trained: Int, effective: Int, ceiling: UInt64, others: UInt64, projector: UInt64) {
        let r = ModelResolver.resolve(activeFileName)
        let p = (settings.contextParams(forModelID: activeFileName) ?? ContextInitParams()).normalized()
        return ModelFit.contextPlan(r, params: p, residentLLMBytes: llm?.modelSizeBytes ?? 0)
    }

    /// The context a load of `r` would use: its saved size, else the automatic one.
    private func effectiveNCtx(_ r: ModelResolution) -> Int {
        let file = ((r.path ?? r.id) as NSString).lastPathComponent
        let p = (settings.contextParams(forModelID: file) ?? ContextInitParams()).normalized()
        return ModelFit.contextPlan(r, params: p, residentLLMBytes: llm?.modelSizeBytes ?? 0).effective
    }

    private func params(nCtx n: Int) -> ContextInitParams {
        var p = llm?.local.contextParams ?? settings.contextParams(forModelID: activeFileName) ?? ContextInitParams()
        p.nCtx = n
        return p
    }

    private func verdict(estimate e: MemoryEstimate, others: UInt64) -> BrainFit {
        let ceiling = MemoryBudget.ceiling()
        let f = ModelFit.classify(projectedBytes: others + e.totalBytes, ceilingBytes: ceiling)
        let head = ceiling > others ? ceiling - others : 0
        return BrainFit(fit: f, needMB: MemoryBudget.mb(e.totalBytes), headroomMB: MemoryBudget.mb(head))
    }

    private var othersBytes: UInt64 { ModelFit.othersBytes(residentLLMBytes: llm?.modelSizeBytes ?? 0) + MemoryBudget.visionBytes }

    func resolution(_ r: ModelRecord) -> ModelResolution {
        ModelResolution(id: r.fileName, entry: catalog.entry(filename: r.fileName), path: store.url(for: r).path)
    }

    /// Memory verdict of a downloaded model at `nCtx` (cached until something changes).
    func fit(_ r: ModelRecord, nCtx n: Int? = nil) -> BrainFit {
        let c = n ?? effectiveNCtx(resolution(r))
        let key = "r|\(r.id)|\(c)"
        if let v = fitCache[key] { return v }
        let v = verdict(estimate: MemoryEstimator.estimate(resolution(r), params: params(nCtx: c)), others: othersBytes)
        fitCache[key] = v
        return v
    }

    func fit(_ e: CatalogEntry, nCtx n: Int? = nil) -> BrainFit {
        let c = n ?? effectiveNCtx(ModelResolution(id: e.hfFilename, entry: e, path: nil))
        let key = "c|\(e.id)|\(c)"
        if let v = fitCache[key] { return v }
        let v = verdict(estimate: ModelCatalog.estimate(e, params: params(nCtx: c)), others: othersBytes)
        fitCache[key] = v
        return v
    }

    /// A Hugging Face file has no geometry yet: the coarse estimate (weights plus a flat allowance).
    func fit(hfFile f: HFFile, nCtx n: Int? = nil) -> BrainFit {
        let c = n ?? 0   // no header yet: no geometry, so the context size does not enter the estimate
        let key = "h|\(f.path)|\(f.size)|\(c)"
        if let v = fitCache[key] { return v }
        let est = MemoryEstimator.estimate(geometry: nil, weightsBytes: UInt64(max(0, f.size)), params: params(nCtx: c))
        let v = verdict(estimate: est, others: othersBytes)
        fitCache[key] = v
        return v
    }

    var activeFit: BrainFit? {
        if let r = activeRecord { return fit(r) }
        if let e = catalog.entry(filename: activeFileName) { return fit(e) }
        return nil
    }

    /// Sets the context size of the active model (0 = automatic) and, when the model is resident, reloads it at that size. Any value up
    /// to the trained length is allowed; one past what fits in memory only gets a warning (`contextWarning`).
    func setNCtx(_ n: Int) async {
        guard let llm else { return }
        let file = activeFileName
        let trained = trainedNCtx
        guard n == 0 || (n >= 256 && (trained == 0 || n <= trained)) else {
            say("The context size must be between 256 and \(trained) tokens.", error: true)
            return
        }
        var p = settings.contextParams(forModelID: file) ?? llm.local.contextParams
        guard n != p.nCtx else { return }
        p.nCtx = n
        settings.setContextParams(p, forModelID: file)
        llm.local.contextParams = p.normalized()
        fitCache.removeAll()
        logger.info("[ui] n_ctx=\(n == 0 ? "automatic" : String(n)) model=\(file)")
        let shown = n == 0 ? autoNCtx : n
        if let w = contextWarning(n) { say(w) }
        guard llm.isModelLoaded, let r = activeRecord else { say("Context \(shown) is used the next time the model loads."); return }
        activating = r.fileName
        defer { activating = nil }
        switch await selector.select(r.fileName, force: true) {
        case .selected, .already: say("Context size set to \(shown) tokens.")
        case .superseded: say("Superseded by a newer model change.")
        case .rejected(_, let reason): say("Reload at \(shown) tokens refused: \(reason)", error: true)
        case .failed(_, let reason, _): say("Reload at \(shown) tokens failed: \(reason)", error: true)
        }
    }

    /// The warning for a context size past what fits in memory (nil when it fits, or when automatic).
    func contextWarning(_ n: Int) -> String? {
        guard n > 0, autoNCtx > 0, n > autoNCtx else { return nil }
        return "\(n) tokens is more than fits in memory next to the speech models (\(autoNCtx) fit): the app may be stopped by the system."
    }

    /// "Use": makes a downloaded model the active one through D06's `ModelSelector.select` (memory gate, last-one-wins,
    /// revert on failure, persisted selection, load state on the face). Returns the outcome name.
    @discardableResult
    func activate(_ r: ModelRecord) async -> String {
        guard llm != nil else { say("The model is not ready yet.", error: true); return "notReady" }
        let file = r.fileName
        activating = file
        defer { activating = nil }
        logger.info("[ui] model activate id=\(file)")
        let outcome = await selector.select(file)
        switch outcome {
        case .selected: say("Now using \(r.displayName).")
        case .already: say("\(r.displayName) is already active.")
        case .superseded: say("Superseded by a newer model change.")
        case .rejected(_, let reason):
            if reason == "wontFit" {
                let f = fit(r)
                say("\(r.displayName) won't fit: needs about \(Int(f.needMB)) MB, \(Int(f.headroomMB)) MB available.", error: true)
            } else { say("Could not use \(r.displayName): \(reason).", error: true) }
        case .failed(_, let reason, _): say("Could not load \(r.displayName): \(reason)", error: true)
        }
        switch outcome {
        case .selected: return "switched"
        case .already: return "already"
        case .superseded: return "superseded"
        case .rejected(_, let reason): return reason
        case .failed: return "failed"
        }
    }

    func delete(_ r: ModelRecord) async {
        do {
            let o = try await store.delete(id: r.id)
            say("Deleted \(r.displayName), freed \(Self.bytes(o.freedBytes)).")
            logger.info("[ui] model deleted id=\(r.id) freed=\(o.freedBytes)")
        } catch { say("\(error)", error: true) }
    }

    func importModel(from url: URL, sha256: String) async {
        do {
            let r = try await store.importModel(from: url, verifySHA256: sha256.isEmpty ? nil : sha256)
            say("Imported \(r.displayName).")
        } catch { say("\(error)", error: true) }
    }

    // MARK: Downloads

    /// Model downloads only: a knowledge pack's download belongs to the Knowledge tab.
    var downloads: [DownloadItem] { testDownloads ?? downloader.downloads.filter { !$0.spec.isPack } }
    func download(_ id: String) -> DownloadItem? { downloads.first { $0.id == id } }
    /// Rows for the Downloads section: everything not finished (queued, running, paused, failed, cancelled).
    var pendingDownloads: [DownloadItem] { downloads.filter { $0.state != .done } }

    func isDownloaded(_ id: String) -> Bool { store.record(id: id) != nil }

    func startDownload(_ spec: DownloadSpec) {
        guard ModelFileStore.validSegments(repo: spec.repo, file: spec.file) else { say("Not a downloadable file: \(spec.id)", error: true); return }
        guard spec.sha256 != nil else { say("\(spec.file) has no checksum on Hugging Face, so it will not be downloaded.", error: true); return }
        downloader.enqueue(spec)
        logger.info("[ui] download started via UI id=\(spec.id) size=\(spec.size)")
        say("Downloading \(spec.file).")
        changed()
    }

    func downloadCatalog(_ e: CatalogEntry) {
        Task {
            do { startDownload(try await ModelDownloader.spec(catalogKey: e.id)) }
            catch { say("\(error)", error: true) }
        }
    }

    func downloadHF(repo: String, file f: HFFile) {
        var spec = DownloadSpec(repo: repo, file: f.path, size: f.size, sha256: f.sha256, url: nil)
        if let p = ModelDownloader.projectorSpec(for: f.path, repo: repo, in: hfProjectors) { spec.companions = [p] }
        startDownload(spec)
    }

    func pause(_ id: String) { downloader.cancel(id: id, keepPartial: true); logger.info("[ui] download paused id=\(id)") }
    func cancel(_ id: String) { downloader.cancel(id: id, keepPartial: false); logger.info("[ui] download cancelled id=\(id)") }
    func resume(_ id: String) {
        guard let it = download(id) else { return }
        downloader.enqueue(it.spec)
        logger.info("[ui] download resumed id=\(id) from=\(it.bytes)")
    }

    // MARK: Hugging Face search

    private func scheduleSearch() {
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await self?.search()
        }
    }

    func search() async {
        searchSeq += 1
        let seq = searchSeq
        hfSearching = true
        hfError = nil
        defer { if seq == searchSeq { hfSearching = false } }
        do {
            let page = try await hf.search(query: query)
            guard seq == searchSeq else { return }
            hfResults = page.items; hfNext = page.nextLink
            logger.info("[ui] hf search q=\(query) results=\(page.items.count)")
        } catch {
            guard seq == searchSeq else { return }
            hfResults = []; hfNext = nil
            hfError = "\(error)"
            logger.info("[ui] hf search failed: \(error)")
        }
    }

    func loadMore() async {
        guard let next = hfNext else { return }
        hfSearching = true
        defer { hfSearching = false }
        do {
            let page = try await hf.search(query: query, nextLink: next)
            hfResults += page.items.filter { n in !hfResults.contains { $0.id == n.id } }
            hfNext = page.nextLink
        } catch { hfError = "\(error)" }
    }

    func openRepo(_ id: String) async {
        hfRepo = id
        hfFiles = []; hfProjectors = []
        hfError = nil
        hfFilesLoading = true
        defer { hfFilesLoading = false }
        do {
            let tree = try await hf.tree(repo: id)
            let files = HFParse.selectableModels(tree)
            guard hfRepo == id else { return }
            hfProjectors = HFParse.projectors(tree)
            hfFiles = files.sorted { $0.size < $1.size }
            logger.info("[ui] hf repo \(id) files=\(files.count)")
        } catch {
            guard hfRepo == id else { return }
            hfError = "\(error)"
        }
    }

    func closeRepo() { hfRepo = nil; hfFiles = []; hfProjectors = [] }

    func setHFForTests(results: [HFModelSummary], repo: String?, files: [HFFile], next: URL? = nil) {
        hfResults = results; hfRepo = repo; hfFiles = files; hfNext = next
    }

    // MARK: Sampling

    var sampling: SamplingParams { llm?.local.sampling ?? settings.sampling(forModelID: activeFileName) ?? SamplingParams.voiceDefault }

    func value(_ key: String) -> Double { (sampling.json[key] as? NSNumber)?.doubleValue ?? 0 }

    /// Edits one parameter: pushed to the live LLM and stored for the active model.
    func setSampling(_ key: String, _ v: Double) {
        guard v.isFinite, let next = try? sampling.applying([key: v]) else { return }
        applySampling(next)
    }

    func setSeed(_ v: Int) { if let next = try? sampling.applying(["seed": v]) { applySampling(next) } }

    private func applySampling(_ p: SamplingParams) {
        llm?.local.setSampling(p, userSet: true)
        settings.setSampling(p, forModelID: activeFileName)
    }

    /// "Reset to model defaults": the GGUF's recommended sampling (else the voice defaults), and forgets the stored values.
    func resetSampling() {
        if let l = llm?.local { l.resetSamplingToModelDefaults() }
        settings.setSampling(nil, forModelID: activeFileName)
        logger.info("[ui] sampling reset to model defaults model=\(activeFileName)")
        say("Sampling reset to the model's defaults.")
    }

    // MARK: Template and thinking

    static let autoTemplateID = "auto"
    /// The conversation the template preview renders.
    static let previewMessages: [ChatMessage] = [
        ChatMessage(role: .system, content: "You are Volocal, a friendly voice assistant."),
        ChatMessage(role: .user, content: "Hello!"),
        ChatMessage(role: .assistant, content: "Hi! How can I help?"),
        ChatMessage(role: .user, content: "What can you do?"),
    ]

    /// The chosen template in the picker: "auto" (the model's own GGUF template) or a preset id.
    var templateChoice: String {
        if let l = llm?.local { return l.autoTemplate ? Self.autoTemplateID : l.template.id }
        return ChatTemplates.preset(settings.templateOverrideID) == nil ? Self.autoTemplateID : settings.templateOverrideID
    }

    var activeTemplate: ChatTemplate {
        llm?.local.template ?? ChatTemplates.preset(settings.templateOverrideID) ?? ChatTemplates.resolve(nil)
    }

    var autoTemplateLabel: String {
        guard let l = llm?.local, let sel = l.templateSelection else { return "from the model file" }
        return "\(sel.template.displayName), \(sel.source)"
    }

    func chooseTemplate(_ id: String) async {
        let want = ChatTemplates.preset(id)?.id ?? ""
        settings.templateOverrideID = want
        if let l = llm?.local { await l.chooseTemplate(want) }
        logger.info("[ui] template=\(want.isEmpty ? Self.autoTemplateID : want)")
        changed()
    }

    /// Auto-compact (4.7) of the active model: on = the prompt carries the memory block and the window moves in steps; off = no memory block and the
    /// oldest exchanges simply leave the window. The notes and summaries are written either way.
    var autoCompact: Bool { settings.autoCompact(forModelID: settings.activeModelID) }

    func setAutoCompact(_ on: Bool) {
        settings.setAutoCompact(on, forModelID: settings.activeModelID)
        llm?.local.memoryPart = nil
        llm?.remoteCut.memory = nil
        NotificationCenter.default.post(name: .conversationSetupChanged, object: nil)
        logger.info("[ui] auto-compact=\(on) model=\(settings.activeModelID)")
        changed()
    }

    var thinking: ThinkingMode { llm?.local.thinking ?? settings.llm.thinking }
    var thinkingSupported: Bool { activeTemplate.thinkingPolicy != .none }

    func setThinking(_ on: Bool) {
        let m: ThinkingMode = on ? .on : .off
        settings.llm.thinking = m
        llm?.local.thinking = m
        logger.info("[tmpl] thinking=\(m.rawValue) source=settings")
        changed()
    }

    /// The preview of what the model is sent: the sample conversation rendered with the template and thinking mode in force.
    var templatePreview: String {
        activeTemplate.render(Self.previewMessages, addGenerationPrompt: true, thinking: thinking)
    }

    // MARK: Reporting

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    func tierEntries() -> [CatalogEntry] { catalog.entries(for: DeviceTierClassifier.current().tier) }

    var json: [String: Any] {
        let a = activeFit
        var o: [String: Any] = [
            "page": page.rawValue, "mode": Self.modeID(settings.llm.mode), "activeModel": activeFileName, "loadState": loadStateLabel, "backend": llm?.effectiveBackendID ?? "unknown",
            "nCtx": nCtx, "template": templateChoice, "templateID": activeTemplate.id, "templatePreview": templatePreview,
            "thinking": thinking.rawValue, "thinkingSupported": thinkingSupported, "sampling": sampling.json,
            "downloads": downloads.map(\.json), "hfQuery": query, "hfResults": hfResults.map(\.id), "hfSearching": hfSearching,
            "hfRepo": hfRepo ?? NSNull(), "hfFiles": hfFiles.map(\.path), "hfError": hfError ?? NSNull(),
            "message": message ?? NSNull(), "storage": ["models": store.totalBytes, "partial": store.partialBytes,
                                                         "free": ModelFileStore.freeForImportantUsage()],
        ]
        o["fit"] = a.map { ["verdict": $0.fit.rawValue, "needMB": $0.needMB, "headroomMB": $0.headroomMB] as [String: Any] } ?? NSNull()
        o["budgetLine"] = budgetLine; o["nCtxAuto"] = autoNCtx; o["nCtxUser"] = userNCtx; o["nCtxTrained"] = trainedNCtx
        o["nCtxWarning"] = contextWarning(userNCtx) ?? NSNull()
        o["autoCompact"] = autoCompact
        o["models"] = store.records.map { r -> [String: Any] in
            let f = fit(r)
            return ["id": r.id, "uiID": r.uiID, "name": r.displayName, "bytes": r.sizeBytes, "active": isActive(r), "fit": f.fit.rawValue, "needMB": f.needMB]
        }
        return o
    }
}
