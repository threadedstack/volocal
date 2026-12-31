import Foundation

private let logger = VLog.logger("llm")

/// Thin coordinator between the pipeline and the LLM backends (A07). It owns the on-device provider and exposes
/// the one `LLMBackend` the pipeline talks to; R02 turns it into the router that adds the remote backend with
/// local fallback. The pipeline never touches llama.cpp types: everything goes through `backend`.
@MainActor
final class LLMManager: ObservableObject {
    /// The on-device model (always present; model load/unload, sampling, template and prefix state live here).
    let local = LocalLlamaProvider()
    /// Replaces the backend the pipeline streams from (tests inject a mock; R02 installs the router).
    var backendOverride: LLMBackend?
    /// The OpenAI-compatible remote backend (R01). Built on first use, so `.localOnly` never constructs it.
    private(set) var remoteIfBuilt: RemoteOpenAIProvider?
    /// Where the remote request's window began and what the last request measured (`cutForRemote`).
    let remoteCut = RemoteHistoryCut()
    var remote: RemoteOpenAIProvider {
        if let r = remoteIfBuilt { return r }
        let r = RemoteOpenAIProvider(
            config: { SettingsStore.shared.llm.remote },
            systemPrompt: { [unowned self] in self.systemPrompt },
            systemParts: { [unowned self] in (self.composed.persona, RulesBlock.render(Array(self.alwaysRules.prefix(self.remoteRuleCount()))), self.composed.suffix) },
            thinkingOff: { [unowned self] in self.local.thinking == .off })
        r.cutHistory = { [unowned self] in await self.cutForRemote($0) }
        remoteIfBuilt = r
        return r
    }
    /// R02: chooses remote/local per `LLMMode` (race, hedge, fallback, circuit breaker). Never constructs the
    /// remote provider while the mode is `.localOnly`.
    private(set) lazy var router: LLMRouter = LLMRouter(
        local: local,
        makeRemote: { [unowned self] in self.remote },
        mode: { SettingsStore.shared.llm.mode },
        firstContentBudget: { SettingsStore.shared.llm.remote.timeoutSeconds })
    /// The backend that answers the next turn: the local provider in `.localOnly` (the router is not involved and
    /// the network is never touched), the router in the two remote modes.
    var backend: LLMBackend {
        if let backendOverride { return backendOverride }
        return SettingsStore.shared.llm.mode == .localOnly ? local : router
    }
    /// What answers, by name: `local`, `remote` (`.remoteOnly`) or `router` (`.remotePreferredWithLocalFallback`).
    var effectiveBackendID: String {
        if let backendOverride { return backendOverride.backendID }
        switch SettingsStore.shared.llm.mode {
        case .localOnly: return "local"
        case .remoteOnly, .perception: return "remote"
        case .remotePreferredWithLocalFallback: return "router"
        }
    }
    /// The route a reply takes when the backend alone decides it (local only, remote only); nil when the router decides per reply and says so with
    /// `.routeChanged`. The pipeline records the route of every reply from this, so a reply never keeps the route of an earlier one.
    static func route(ofBackend id: String) -> String? { id == "local" || id == "remote" ? id : nil }
    var fixedRoute: String? { Self.route(ofBackend: effectiveBackendID) }
    /// First STT partial of an utterance: wakes the remote path ahead of the final transcript.
    func prewarmRemote() {
        guard backendOverride == nil, SettingsStore.shared.llm.mode != .localOnly else { return }
        router.prewarm()
    }

    /// Called (on the MainActor) after the app resigned active and any in-flight decode was aborted.
    var onInterrupted: (() -> Void)? {
        get { local.onInterrupted }
        set { local.onInterrupted = newValue }
    }

    /// The composed system prompt in force (M01; P01 swaps personas through `applyPrompt`).
    private(set) var composed = PromptComposer.compose()

    /// Full system prompt (persona + mood instruction). Remote providers MUST send this, never a raw persona,
    /// so the mood instruction reaches every model.
    var systemPrompt: String { composed.full }
    /// The active backend's verbatim call text of the last tool step (nil: remote or none).
    var lastToolCallText: String? { backend.lastToolCallText }

    init() {
        applyPrompt(composed)
        local.onTemplateVerdict = { file, v in LocalModelStore.shared.recordTemplateVerdict(fileName: file, verdict: v) }
        NotificationCenter.default.addObserver(forName: .remoteTestSucceeded, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.router.resetBreaker() }
        }
        // The suffix carries the perception paragraph only in perception mode: a mode change re-applies the prompt.
        NotificationCenter.default.addObserver(forName: .llmModeChanged, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.applyPrompt(self.composed); self.followMode() }
        }
        local.onResidency = { [weak self] e in
            guard let self else { return }
            switch e {
            case .parked: self.loadState = .idle
            case .reloading: self.loadState = .loading(self.loadedModelID ?? "?")
            case .resident: self.loadState = .ready(self.loadedModelID ?? "?")
            case .failed(let m): self.loadState = .failed(m)
            }
        }
    }

    /// Installs a composed prompt on the local provider (persona text + protected mood-instruction suffix).
    func applyPrompt(_ c: PromptComposer.Composed) {
        var c = c
        c.rules = RulesBlock.render(alwaysRules)
        c.perception = SettingsStore.shared.llm.mode == .perception
        composed = c
        local.persona = c.persona
        local.alwaysRuleTexts = alwaysRules
        local.protectedSuffix = c.suffix
    }

    /// What search leaves out because the prompts show it (4.9): the rows of the memory block the path that answers carries. A remote conversation
    /// carries the remote request's block, the others the local prompt's.
    func shownMemory() -> MemoryShown {
        MemoryShown(parts: [SettingsStore.shared.llm.mode == .localOnly ? local.memoryPart : remoteCut.memory].compactMap { $0 })
    }

    /// The row of the first verbatim exchange of the prompt in use when its memory block had to cut entries for room, else nil: the notes are
    /// leaving the next exchange without room, so the current day's oldest notes are folded early (4.3).
    func overflowFirstVerbatimSeq() -> Int64? {
        let part = SettingsStore.shared.llm.mode == .localOnly ? local.memoryPart : remoteCut.memory
        guard let part, part.block.cutEntries > 0 else { return nil }
        return part.firstVerbatimSeq
    }

    /// The user's always-rules that are on, in list order (R01a); they sit after the persona in the prompt of both paths.
    private(set) var alwaysRules: [String] = []

    /// How many of the always-rules a remote request carries: the same whole-rules selection as the local prompt, against the remote
    /// window (what the server reports, else the user's value, else the local `n`).
    func remoteRuleCount(settings: SettingsStore = .shared) -> Int {
        guard !alwaysRules.isEmpty else { return 0 }
        return local.ruleSelection(window: remoteWindowTokens(settings: settings))
    }

    /// The remote window in force: what the server reported, else the user's setting, else the local window.
    func remoteWindowTokens(settings: SettingsStore = .shared) -> Int {
        let cfg = settings.llm.remote
        let loaded = local.context != nil, n = local.contextTokens
        return RemoteWindow.resolve(reported: RemoteWindowLookup.cached(cfg), user: cfg.contextWindow, local: loaded ? n : nil, planned: n).tokens
    }

    /// Installs the always-rules on the composed prompt in force (`RuleStore` calls it after every change).
    func setAlwaysRules(_ texts: [String]) {
        alwaysRules = texts
        applyPrompt(composed)
    }

    /// Token overhead of the composed prompt with the loaded tokenizer (`[prompt] tokens= instr_tokens=`), nil without a model.
    func measurePrompt() async -> (tokens: Int, instructionTokens: Int)? {
        guard let ctx = local.context else { return nil }
        let t = await ctx.tokenCount(composed.full)
        let i = await ctx.tokenCount(composed.instruction)
        logger.info("[prompt] tokens=\(t) instr_tokens=\(i)")
        return (t, i)
    }

    /// File name of the model last loaded through this manager (persona default-model switching compares it).
    private(set) var loadedModelID: String?

    var isModelLoaded: Bool { local.isModelLoaded }
    var modelSizeBytes: UInt64 { local.modelSizeBytes }

    /// Load lifecycle (`[model] load` log). Shown by D06 on the face/drawer; read by the harness `state.llm`.
    @Published private(set) var loadState: ModelLoadState = .idle

    func loadModel(path: String, trusted: Bool = true) async throws {
        try await trackedLoad(path: path, verb: "load", trusted: trusted)
    }

    /// Hot swap (A07): unload the resident model, settle 100 ms, load `path`. Never two contexts resident;
    /// the newest request wins when several arrive back to back.
    /// File name of the model whose load is in flight (the newest request); nil when idle.
    private(set) var pendingModelID: String?
    /// The model the LLM is on or is about to be on. `loadedModelID` alone is stale while a swap is running, so a
    /// request that compares against it (persona revert) would wrongly conclude the old model is still wanted.
    var effectiveModelID: String? {
        if let p = pendingModelID ?? loadedModelID { return p }
        // Perception mode loads nothing: the selected model is the one a switch out of the mode loads.
        return LocalModelPolicy.shouldLoad(mode: SettingsStore.shared.llm.mode) ? nil : wanted.map { ($0.path as NSString).lastPathComponent }
    }

    /// The model last asked for, loaded or not (perception mode skips the load): what a switch out of perception loads.
    private var wanted: (path: String, trusted: Bool)?
    /// The mode `followMode` last saw: a load follows only a change out of perception, not every mode change.
    private var lastMode = SettingsStore.shared.llm.mode

    /// The model was removed from the phone: there is nothing left for a switch out of perception to load.
    func forgetWanted() { wanted = nil }

    /// The mode changed (`.llmModeChanged`): into perception the model and projector are freed, out of it the selected model loads
    /// the way a launch would.
    private func followMode() {
        let mode = SettingsStore.shared.llm.mode
        defer { lastMode = mode }
        guard mode != lastMode else { return }
        let holds = local.isModelLoaded || local.parkedForBackground || pendingModelID != nil
        switch LocalModelPolicy.onModeChange(from: lastMode, to: mode, holdsModel: holds, wanted: wanted != nil) {
        case .unload: unloadModel()
        case .load:
            guard let w = wanted else { return }
            Task { @MainActor in
                do {
                    prepareLoad(modelID: (w.path as NSString).lastPathComponent)   // the model's own context and sampling, as a select does
                    try await swapModel(path: w.path, trusted: w.trusted)
                    _ = await PersonaStore.shared.applyActive(switchModel: false)   // fitted to the context now resident
                } catch is CancellationError {}
                catch { logger.error("[model] load after mode change failed: \(error.localizedDescription)") }
            }
        case .none: break
        }
    }

    func swapModel(path: String, trusted: Bool = true) async throws {
        logger.info("[llm.local] swap to=\((path as NSString).lastPathComponent) from=\(local.isModelLoaded ? "resident" : "none")")
        try await trackedLoad(path: path, verb: "swap", trusted: trusted)
    }

    /// Newest load request number: a superseded load must not clear the crash-loop sentinel the newer one wrote.
    private var loadSeq = 0

    private func trackedLoad(path: String, verb: String, trusted: Bool) async throws {
        let id = (path as NSString).lastPathComponent
        wanted = (path, trusted)
        guard LocalModelPolicy.shouldLoad(mode: SettingsStore.shared.llm.mode) else {
            logger.info("[model] load skipped id=\(id) via=\(verb) mode=perception")
            return
        }
        pendingModelID = id
        loadSeq += 1
        let mySeq = loadSeq
        // D06 crash-loop guard: flushed BEFORE the load, cleared when it returns (any clean outcome). Covers
        // boot, select, persona switches and imports alike because they all load through here.
        SettingsStore.shared.beginLoading(modelID: id)
        SettingsStore.shared.beginOverrideLoad(modelID: id)   // cleared after the first reply, or when the load fails cleanly
        defer {
            if pendingModelID == id { pendingModelID = nil }
            if mySeq == loadSeq { SettingsStore.shared.endLoading() }
        }
        let freedMB = MemoryBudget.mb(local.modelSizeBytes)
        if local.isModelLoaded {
            loadState = .unloading
            logger.info("[model] unload id=\(loadedModelID ?? "?") freed_mb=\(freedMB)")
        }
        loadState = .loading(id)
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            try await local.loadModel(path: path, trusted: trusted)
            // A switch into perception while this load ran freed the context: nothing is resident to record.
            guard local.isModelLoaded else {
                loadState = .idle
                if mySeq == loadSeq { SettingsStore.shared.endOverrideLoad() }
                return
            }
            loadedModelID = id
            loadState = .ready(id)
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            logger.info("[model] load id=\(id) ms=\(ms) via=\(verb) size_mb=\(MemoryBudget.mb(local.modelSizeBytes))")
        } catch is CancellationError where !LocalModelPolicy.shouldLoad(mode: SettingsStore.shared.llm.mode) {
            loadState = .idle   // superseded by the switch into perception: not a failure
            if mySeq == loadSeq { SettingsStore.shared.endOverrideLoad() }
            throw CancellationError()
        } catch {
            loadState = local.isModelLoaded ? .ready(loadedModelID ?? id) : .failed("\(error.localizedDescription)")
            logger.error("[model] load id=\(id) failed via=\(verb): \(error.localizedDescription)")
            if mySeq == loadSeq { SettingsStore.shared.endOverrideLoad() }
            throw error
        }
    }

    func unloadModel() {
        logger.info("[model] unload id=\(loadedModelID ?? "?") freed_mb=\(MemoryBudget.mb(local.modelSizeBytes))")
        local.unloadModel(); loadedModelID = nil; loadState = .idle
    }

    /// Starts the next reply on the active backend.
    /// `tools` are the tools this pass may call; `renderTools` are the definitions the on-device prompt always carries.
    func streamResponse(messages: [ChatMessage], tools: [ToolSpec] = [], renderTools: [ToolSpec] = []) -> AsyncThrowingStream<LLMEvent, Error> {
        local.promptTools = renderTools
        // Each pass starts with no window recorded: the providers that run it set theirs (`retainedID`).
        local.clearRetained(); remoteCut.retainedID = nil
        if SettingsStore.shared.llm.mode != .localOnly { remote.promptTools = renderTools }
        if backendOverride == nil, SettingsStore.shared.llm.mode == .localOnly { RouteStatus.shared.set(.ok) }
        return backend.streamResponse(messages: messages, params: local.sampling, tools: tools)
    }

    func cancel() {
        backend.cancel()
        if backendOverride != nil || backend.backendID != "local" { local.cancel() }
        remoteIfBuilt?.cancel()
        local.cancelWarm()
    }
}
