import Foundation
import UIKit
import os

private let logger = VLog.logger("llm")

/// The on-device `LLMBackend` (A07): owns the llama.cpp `LlamaContext`, the chat template, ThinkFilter and
/// UTF-8 decoding, prefix reuse (seq_rm / checkpoints) and the model load/unload lifecycle.
@MainActor
final class LocalLlamaProvider: ObservableObject, LLMBackend, RoutableLocal {
    nonisolated var backendID: String { "local" }
    var isReady: Bool { llamaContext != nil && !isInactive }

    @Published var response: String = ""
    /// Every way a turn ends (completed, cancelled, warm-up, stopped) passes through here, so a warning deferred behind it is decided then.
    @Published var isGenerating: Bool = false { didSet { if oldValue && !isGenerating { runDeferredWarning() } } }
    @Published var error: String?
    @Published var tokensPerSecond: Double = 0

    /// A warning deferred behind a turn of another context is not this context's.
    private(set) var llamaContext: LlamaContext? { didSet { if oldValue !== llamaContext { warningDeferred = false; settleTurn = nil } } }
    private var generationTask: Task<Void, Never>?
    /// Monotonic id of the newest `generate` call. Everything a task publishes is gated on it, so a
    /// superseded task can never touch `response`/`isGenerating` or yield into the new stream.
    private(set) var turnSeq: UInt64 = 0
    private var activeSeq: UInt64 = 0
    private(set) var isBackgrounded = false
    /// True between willResignActive and didBecomeActive: no turn may start (or keep prefilling) then.
    private(set) var isInactive = false
    private var observers: [NSObjectProtocol] = []

    /// Outcome of the most recent turn (harness `state.llm`; also logged as `[llm.gen] done`).
    private(set) var lastReason: String = ""
    private(set) var lastTokenCount = 0
    private(set) var supersededCount = 0
    private(set) var lastTurnID: UInt64 = 0
    /// Last resign-active abort: wait for the in-flight decode (ms) and whether it was idle (harness/tests).
    private(set) var lastResignWaitMs = 0.0
    private(set) var lastResignIdle = true
    private(set) var resignCount = 0

    // MARK: D05 memory lifecycle
    /// True while the model is unloaded because the app is in the background (the weights are Metal-wired memory
    /// iOS may not keep; released after the in-flight decode returned, re-created on foreground).
    private(set) var parkedForBackground = false
    private(set) var backgroundUnloads = 0
    private(set) var lastParkFreedMB = 0.0
    private(set) var lastReloadMs = 0.0
    private(set) var reloadCount = 0
    private var reloadTask: Task<Void, Never>?
    /// True from the return to the foreground until the model (and its projector) are back.
    var reloadInFlight: Bool { reloadTask != nil }
    /// Returns once the reload after a background (if one is running) is over.
    func awaitReload() async { await reloadTask?.value }
    private(set) var memoryWarnings = 0
    private(set) var lastWarningDroppedMB = 0.0
    /// What the phone showed at the last memory warning (C01 evidence): the footprint, the memory still available to the app, and whether the projector was resident.
    private(set) var lastWarningFootprintMB = 0.0
    private(set) var lastWarningAvailableMB = 0.0
    private(set) var lastWarningProjectorLoaded = false
    /// What the last warning freed (projector, checkpoint kinds); empty when the process was inside the floor.
    private(set) var lastWarningShed: [String] = []
    /// The last warning in numbers (harness `ctx_matrix`, `lifecycle_probe`): what it freed and why, all bytes in MB.
    private(set) var lastWarningDetail: [String: Any] = [:]
    /// Every warning's detail since launch (at most 16), oldest first.
    private(set) var warningHistory: [[String: Any]] = []
    /// What the plan puts in the footprint of the loaded model: other models + projector and encoder buffer + the estimate's footprint.
    private(set) var plannedFootprintBytes: UInt64 = 0
    /// Estimator prediction vs the footprint growth measured around the last `llama_init_from_model`.
    private(set) var lastEstimate: LoadEstimateReport?
    /// Reports parking/reload to `LLMManager` (load state).
    var onResidency: ((LLMResidencyEvent) -> Void)?
    /// Called with the file name and verdict after every automatic template choice (D06 persists it in the model record).
    var onTemplateVerdict: ((String, TemplateVerdict) -> Void)?
    /// Foreground-return reload budget (plan R2: <= ~3 s).
    static let reloadBudgetMs = 3000.0

    /// Called (on the MainActor) after the app resigned active and any in-flight decode was aborted.
    var onInterrupted: (() -> Void)?

    /// Generation parameters in force (A05). Voice defaults until a model recommendation (GGUF
    /// `general.sampling.*`) or the user (`setSampling`) changes them; A06 persists them per model.
    private(set) var sampling = SamplingParams.voiceDefault { didSet { BrainChange.post() } }
    /// True once the user/harness chose the sampling: a model load no longer reseeds it from the GGUF.
    private(set) var samplingIsUserSet = false
    /// Context-creation parameters used by the next `loadModel` (A06 persists them per model).
    var contextParams = ContextInitParams() { didSet { BrainChange.post() } }
    /// Speech priority: awaited before every decode step; returns the seconds the LLM waited so synthesis could run
    /// (excluded from the reported tokens/s). Set by the pipeline; nil = never yield.
    var speechYield: (@MainActor () async -> Double)?

    /// With every layer on the GPU the CPU threads only feed Metal, and the speech synthesizer needs the cores
    /// (A15: 2 performance cores): one thread, so no second llama thread spins against CoreML. nil = leave the counts.
    static func speechThreadCap(for report: ContextLoadReport) -> Int? {
        #if targetEnvironment(simulator)
        return nil
        #else
        report.nGpuLayers >= 99 && report.nThreads > 1 ? 1 : nil
        #endif
    }

    /// Reply cap per turn; counts only tokens after `</think>` (`SamplingParams.maxTokens`).
    var maxTokens: Int {
        get { sampling.maxTokens }
        set { sampling.maxTokens = max(1, newValue); samplingIsUserSet = true }
    }

    /// Replaces the sampling parameters (clamped) and pushes them to the loaded context.
    func setSampling(_ p: SamplingParams, userSet: Bool = true) {
        sampling = p.clamped()
        samplingIsUserSet = userSet || samplingIsUserSet
        logger.info("[sampler] set \(sampling.chainDescription) temp=\(sampling.temperature) topK=\(sampling.topK) topP=\(sampling.topP) minP=\(sampling.minP) seed=\(sampling.seed) maxTokens=\(sampling.maxTokens) thinkBudget=\(sampling.thinkBudget)")
    }

    /// Puts back sampling a check took a copy of, with its user-set flag as it was.
    func restoreSampling(_ p: SamplingParams, userSet: Bool) {
        setSampling(p, userSet: false)
        samplingIsUserSet = userSet
    }

    /// 'Reset to model defaults': the GGUF recommendation layered over the voice defaults.
    var modelDefaultSampling: SamplingParams { SamplingParams.voiceDefault.seeded(from: ggufMeta?.recommendedSampling ?? [:]) }
    func resetSamplingToModelDefaults() {
        samplingIsUserSet = false
        setSampling(SamplingParams.voiceDefault.seeded(from: ggufMeta?.recommendedSampling ?? [:]), userSet: false)
    }
    /// Facts about the last context creation (n_ubatch, threads, KV types, retry, measured resident MB).
    var loadReport: ContextLoadReport? { llamaContext?.loadReport }

    /// Background work (context plan 4.4): what C01 proved for the loaded model, the measured prefill speed, the step in progress.
    let background = BackgroundWork()
    /// The geometry and the context parameters of the loaded model: the fit check of a second context needs them.
    private(set) var loadedGeometry: ModelGeometry?
    private(set) var loadedParams = ContextInitParams()

    /// The template tokens of the last prompt sent (role markers, the empty-think block, the mood prefill): the history room of the
    /// next turn takes them out before its own prompt exists. Each turn measures its own prompt whole and corrects what this left over.
    private(set) var lastTemplateTokens = 0
    /// The message the history window began at on the last turn (`ChatMessage.sourceID`): the in-RAM history keeps nothing before it.
    /// Nil before a turn, after a reset, and when the manager cleared it for a new pass.
    private(set) var retainedID: UUID?
    func clearRetained() { retainedID = nil }
    /// Start index the previous turn used (hysteresis: keeps the token prefix stable between cuts).
    var historyStart = 0
    /// Content anchor of the message at `historyStart`: the hint is only honoured when that message is still at
    /// that index (a reset chat or a front-trimmed history makes it stale, then the window restarts at 0).
    var historyAnchor: String?
    /// Tail of the serialized load chain: a load starts only after every earlier load has finished.
    private var loadTail: Task<Void, Never>?
    /// Prefix reuse (A07). `false` forces a full re-prefill every turn (parity runs, harness `prefix_mode`).
    var prefixReuseEnabled = true
    /// Facts about the most recent turn's prefix handling (harness `state.llm.prefix`, tests).
    private(set) var lastPrefix: PrefillStats?
    private(set) var lastTTFTms = 0.0
    /// What was measured of each model file: prompt read speed and its normal turns' first-word delay (context plan 4.10).
    private var measured: [String: ReadMeasurements] = [:]
    var readMeasurements: ReadMeasurements { measured[loadedPath ?? ""] ?? ReadMeasurements() }
    private(set) var lastHistoryKept = 0
    /// How many turns the fitter dropped after the window was chosen on the last prompt (0 when the window is what was sent).
    private(set) var lastFitDropped = 0
    private(set) var prefixTurns: [[String: Any]] = []
    /// Last load: wall ms and phys_footprint after (MB).
    private(set) var lastLoadMs = 0.0
    private(set) var lastLoadFootprintMB = 0.0
    /// Model swaps strictly one at a time, last request wins (A07).
    private var loadGeneration = 0
    private var loadsInFlight = 0
    /// A model load is queued or running (idle work waits).
    var isLoadingModel: Bool { loadsInFlight > 0 }
    private(set) var swapCount = 0
    /// `LlamaContext.liveContexts` right after the last context was created (1 means the old one was freed first).
    private(set) var liveContextsAtLastCreate = 0
    /// Number of loads currently inside `LlamaContext.create` (observable so tests need no timing guesses).
    private(set) var contextsBeingCreated = 0

    /// Persona text. Truncated first when the system prompt cannot fit the window (R2). P01 replaces this.
    var persona = """
    You are Volocal, a helpful voice assistant running entirely on-device. \
    Keep responses concise and conversational — typically 1-3 sentences. \
    You're speaking out loud, so avoid markdown, code blocks, or lists. \
    Be friendly, direct, and natural.
    """
    /// The user's always-rules that are on, in list order (R01a). They follow the persona in the system prompt; the fitter puts in the
    /// longest prefix of them that fits, each whole.
    var alwaysRuleTexts: [String] = []
    /// All of them as one block ("" when there are none), before the fit.
    var alwaysRules: String { alwaysRuleTexts.isEmpty ? "" : RulesBlock.render(alwaysRuleTexts) }
    /// The persona and every rule that is on, before the fit.
    var personaSide: String { alwaysRuleTexts.isEmpty ? persona : persona + PromptComposer.separator + alwaysRules }

    /// Always-kept tail of the system prompt (the mood instruction, M01). Never truncated.
    var protectedSuffix = ""

    /// The saved history the prompt can carry (4.2): notes, summaries and facts; nil in the tests that have no timeline.
    var memory: MemoryContext?
    /// The memory block the last prompt carried (4.4): kept while the window's first exchange is the one it was built for, so the bytes in front
    /// of the window stay the same between steps. Cleared with the cells (a model load, Reset chat).
    var memoryPart: MemoryPart?

    /// Chat template preset and thinking mode for this model (A04; A06/S02 make them settings, A04b adds
    /// GGUF/Jinja). Default: the Qwen3 preset with thinking off (empty think block), the shipped model's mode.
    var template: ChatTemplate = ChatTemplates.qwen3 { didSet { BrainChange.post() } }
    var thinking: ThinkingMode = .off { didSet { BrainChange.post() } }
    /// The preset the user chose in Settings > Brain for the active model ("" = the model's own GGUF template).
    /// Reapplied after every load of that model.
    var userTemplateID = ""
    /// True (default) = the template comes from the loaded GGUF (A04b) with no user choice; a user-chosen
    /// preset (`set_template`, S02) turns it off.
    var autoTemplate = true
    /// Metadata and template choice for the loaded GGUF (nil until a model with metadata is loaded).
    private(set) var ggufMeta: GGUFMetadata?
    private(set) var templateSelection: TemplateSelection?
    private var loadedPath: String?
    private var lastLoadOptions: LlamaLoadOptions?
    /// The options the caller asked for. A reload after a background unload starts from these.
    private var lastRequestedOptions: LlamaLoadOptions?
    private var rebuildTask: Task<Void, Never>?
    /// Contexts rebuilt after a failed decode (harness/tests).
    private(set) var rebuildCount = 0
    /// Stop strings in force (template + EOS), `[tmpl]` log and `state.llm`.
    var stopWords: [String] { StopWords.collect(template: template) }
    /// Think-block characters removed from the last turn (`[think] stripped chars=`).
    private(set) var lastThinkStripped = 0
    private(set) var lastStopMatched: String?
    private(set) var lastPrompt = ""

    // MARK: Native tool calling (V04d)

    /// Tool format id chosen by the user for the loaded model ("" = from its template and architecture).
    var toolFormatOverride = "" { didSet { toolFormatCache = nil } }
    /// The day the conversation started (Llama 3 writes it in the system prompt; it must not move while the conversation goes on).
    private var conversationStart = Date()
    private var toolFormatCache: (key: String, format: any ToolFormat)?
    /// The call markup of the step just emitted as `.toolCalls`, exactly as the model generated it.
    private(set) var lastToolCallText: String?
    /// The tools the conversation's prompt always carries (their definitions are written on every pass, so the prompt stays in the model's
    /// trained format and its prefix and checkpoints match); a pass offered no tools still renders them and cannot call one.
    var promptTools: [ToolSpec] {
        // Between turns the next prompt carries the tools on offer now (the registry's enabled ones), so the budget read before the first turn of a
        // launch, or after the camera was switched, counts them; during a turn it is what that turn was started with.
        get { (isGenerating ? nil : toolSource?()) ?? storedPromptTools }
        set { storedPromptTools = newValue }
    }
    private var storedPromptTools: [ToolSpec] = []
    /// The tools the app offers now; set by the pipeline once its registry exists.
    var toolSource: (@MainActor () -> [ToolSpec])?
    /// What the last tool-enabled pass did (harness `tool_state`, tests).
    struct ToolPassReport: Equatable {
        var format = ""
        /// The model's top first choice, and whether it was the call opener (nil when no first-position check ran).
        var firstTop: String?
        /// The model's probability for the call opener at the first position.
        var pOpener: Double?
        var firstWasCall: Bool?
        var grammarArmed = false
        var grammarTriggered = false
        var calls = 0
    }
    private(set) var lastToolPass: ToolPassReport?

    /// The format the loaded model's tool calls are written in (logged once per model: `[tool] format=`).
    func toolFormat() -> any ToolFormat {
        // A harness/test override wins; else the model's own record (Settings > Brain, `LocalModelStore.setToolFormat`).
        let file = loadedPath.map { ($0 as NSString).lastPathComponent }
        let stored = file.flatMap { f in LocalModelStore.shared.records.first { $0.fileName == f }?.toolFormat }
        let override = toolFormatOverride.isEmpty ? stored : toolFormatOverride
        let key = "\(loadedPath ?? "")|\(template.id)|\(override ?? "")"
        if let c = toolFormatCache, c.key == key { return c.format }
        let f = ToolFormatResolver.resolve(templateText: ggufMeta?.chatTemplate, arch: ggufMeta?.arch,
                                           override: override, conversationStart: conversationStart)
        toolFormatCache = (key, f)
        return f
    }

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willResignActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            // Backgrounding can arrive WITHOUT a willResignActive (a system overlay holds the scene at
            // foreground-inactive): GPU work submitted after this point fails, so abort the decode now (G1 #9).
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isBackgrounded = true
                if !self.isInactive { self.willResignActive() }
                self.parkForBackground()
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        })
        // Returning to the foreground ends the background state even when the scene never reached `active`
        // (a system overlay can hold it at foreground-inactive); otherwise every later turn is skipped.
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Work queued on the resident context from synchronous code (projector free, checkpoint drop). Each task holds the context, so
    /// a swap waits for them: the old context is then really gone before the new one is created, never alive beside it.
    private var contextWork: [Task<Void, Never>] = []
    func trackContextWork(_ t: Task<Void, Never>) { contextWork.append(t) }

    /// Waits for that queued work, so nothing keeps the old context alive into the next load.
    private func drainContextWork() async {
        let queued = contextWork; contextWork = []
        for t in queued { await t.value }
    }

    /// Frees the resident context BEFORE a new one is created (never two weight sets in memory) and gives the
    /// allocator 100 ms to return the pages.
    private func releaseForSwap() async {
        guard llamaContext != nil else { await drainContextWork(); return }
        stopGeneration()
        dropBackgroundState()   // the job stops and the build lane and its second context go before the old context is waited for (queued, so drained below)
        await dropVisionNow()   // on the actor: after the cancelled prefill returned, before the model is freed
        await drainContextWork()
        llamaContext = nil
        ggufMeta = nil
        templateSelection = nil
        historyStart = 0; historyAnchor = nil; lastTemplateTokens = 0; retainedID = nil
        try? await Task.sleep(for: .milliseconds(100))
    }

    func loadModel(path: String, contextSize: UInt32? = nil, trusted: Bool = true) async throws {
        var o = LlamaLoadOptions()
        o.params = contextParams
        if let contextSize { o.contextSize = contextSize }
        o.sampling = sampling
        try await loadModel(path: path, options: o, trusted: trusted)
    }

    /// `trusted` = the shipped default or a catalog model (R3-24): never permanently blocked by the sentinel.
    /// Untrusted files (imports) stay hard-blocked after 2 consecutive stale launches.
    func loadModel(path: String, options: LlamaLoadOptions, trusted: Bool = true, isReload: Bool = false) async throws {
        settledThisLoad = [:]
        NotificationCenter.default.post(name: .conversationSetupChanged, object: nil)
        loadsInFlight += 1
        defer {
            loadsInFlight -= 1
            if loadsInFlight == 0 { NotificationCenter.default.post(name: .conversationSetupChanged, object: nil) }   // idle work looks again
        }
        loadGeneration += 1
        let myLoad = loadGeneration
        // Loads are serialized (never two weight sets resident): this one waits for every earlier load to
        // finish and release before it touches the context.
        let prev = loadTail
        let task = Task { () throws -> Void in
            _ = await prev?.result
            try await self.performLoad(path: path, options: options, trusted: trusted, myLoad: myLoad, isReload: isReload)
        }
        loadTail = Task { _ = await task.result }
        try await task.value
    }

    private func performLoad(path: String, options: LlamaLoadOptions, trusted: Bool, myLoad: Int, isReload: Bool) async throws {
        guard myLoad == loadGeneration else {
            logger.info("[llm.local] load superseded before start path=\((path as NSString).lastPathComponent)")
            throw CancellationError()
        }
        let loadStart = CFAbsoluteTimeGetCurrent()
        // Untrusted-file rule (A04b): structural validation and the cached, sentinel-guarded metadata read come
        // BEFORE the weights are loaded; a corrupt file never reaches the full llama load. Both run off the
        // MainActor.
        let meta = try await Task.detached { try GGUFInfoStore.shared.metadata(path: path, trusted: trusted) }.value
        // Validated first: a bad file must not cost the user the model that is already loaded.
        if !isReload { visionPath = nil }   // a projector belongs to its model
        if llamaContext != nil { swapCount += 1 }
        await releaseForSwap()
        // Last request wins: a newer load/unload issued while this one waited supersedes it.
        guard myLoad == loadGeneration else {
            logger.info("[llm.local] load superseded path=\((path as NSString).lastPathComponent)")
            throw CancellationError()
        }
        let footprintBase = await MemoryBudget.settledFootprint()   // the previous weights are gone: base of this load's delta
        logger.info("[llm.local] old context freed before the new one is created footprint_mb=\(MemoryBudget.mb(footprintBase)) live_contexts=\(LlamaContext.liveContexts)")
        let metalCold = !MetalRuntime.isWarm   // this load is the process's first Metal user: it pays the runtime init
        var base = options
        // R2: a quantized KV cache is pointless on hybrid architectures (tiny KV): keep f16 there.
        if base.params.cacheTypeK.isQuantized || base.params.cacheTypeV.isQuantized,
           ContextInitParams.hybridArchitectures.contains(meta.arch) {
            logger.info("[llm.local] kv quant skipped arch=\(meta.arch) requested=\(base.params.cacheTypeK.rawValue)/\(base.params.cacheTypeV.rawValue)")
            base.params = base.params.withF16KV()
        }
        if !samplingIsUserSet {   // model-recommended sampling seeds the defaults (A04b -> A05)
            sampling = SamplingParams.voiceDefault.seeded(from: meta.recommendedSampling)
            sampling.maxTokens = SamplingParams.voiceDefault.maxTokens
        }
        base.sampling = sampling
        // What loads beside the model and anchors its memory estimate (the catalog's measured growth).
        let entry = ModelCatalog.bundled.entry(filename: (path as NSString).lastPathComponent)
        base.anchorMB = entry?.measuredLoadMB
        if let m = entry?.mmproj { base.reserveBytes = UInt64(m.sizeBytes) + MemoryEstimator.visionEncoderBufferBytes }
        else if let v = visionPath, let n = (try? FileManager.default.attributesOfItem(atPath: v)[.size] as? NSNumber)?.uint64Value {
            base.reserveBytes = n + MemoryEstimator.visionEncoderBufferBytes
        }
        // What C01 proved for this model: with a second sequence in the unified buffer (mechanism 2) the context holds two sequences in one
        // buffer, so `n_ctx` stays the total the conversation may use (4.4).
        let calibrated = ContextCalibration.bundled.model(forFile: (path as NSString).lastPathComponent)
        // (A second context refused at the trigger falls back to the shared-cell bound, so that mechanism's model holds the second sequence too.)
        if calibrated?.buildMechanism == .sharedCells || calibrated?.buildMechanism == .secondContext { base.params.nSeqMax = 2; base.params.kvUnified = true }
        base.buildMechanism = calibrated?.buildMechanism; base.swapWay = calibrated?.swapWayProven ?? .seqCopy
        // Automatic context size: decided here with the same plan the settings and the memory gate use, then never changed.
        if base.params.nCtx <= 0 {
            base.params.nCtx = ModelFit.contextPlan(ModelResolver.resolve(path), params: base.params.normalized(), residentLLMBytes: 0).automatic
        }
        let opts = base
        let sentinel = ModelSentinel.shared
        func attempt(_ o: LlamaLoadOptions) async throws -> LlamaContext {
            contextsBeingCreated += 1
            defer { contextsBeingCreated -= 1 }
            return try await Task.detached { try sentinel.guarded(op: "loading", path: path, enforce: !trusted) { try LlamaContext.create(path: path, options: o) } }.value
        }
        let created = try await attempt(opts)
        // A newer load/unload arrived while this context was being created: drop it, the newest request wins.
        guard myLoad == loadGeneration else {
            logger.info("[llm.local] load superseded after create path=\((path as NSString).lastPathComponent)")
            try? await Task.sleep(for: .milliseconds(100))
            throw CancellationError()
        }
        llamaContext = created
        background.configure(calibrated)
        memoryPart = nil   // the cells and the tokenizer are new: the memory block is built again for the first prompt
        configureJobs(created)
        loadedParams = opts.params
        loadedParams.nCtx = created.contextSize
        // A rebuild or a reload after the background parks loads exactly the context size decided now.
        var resolved = opts; resolved.params.nCtx = created.contextSize
        var requested = options; requested.params.nCtx = created.contextSize
        lastLoadOptions = resolved
        lastRequestedOptions = requested
        if let prev = loadedPath, prev != path { userTemplateID = "" }   // the chosen preset was for the previous model
        if loadedPath != path { autoTemplate = true }   // a user-chosen preset belongs to the previous model
        ggufMeta = meta
        loadedPath = path
        lastBudgetCapture = nil
        if autoTemplate { await selectGGUFTemplate() }
        applyUserTemplate()
        liveContextsAtLastCreate = LlamaContext.liveContexts
        prefixTurns = []
        lastLoadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000
        lastLoadFootprintMB = MemoryBudget.mb(MemoryBudget.footprint())
        let rec = llamaContext?.isRecurrent ?? false
        await recordEstimate(path: path, context: created, footprintBase: footprintBase, metalCold: metalCold, isReload: isReload)
        logger.info("[llm.local] load ms=\(String(format: "%.0f", lastLoadMs)) footprint=\(String(format: "%.0f", lastLoadFootprintMB)) arch=\(meta.arch) recurrent=\(rec) prefix_reuse=\(!rec) contexts=\(LlamaContext.liveContexts)")
    }

    /// `[mem] est= actual=`: the estimator (catalog-anchored, never the run-time measured override) against `phys_footprint` growth
    /// around `llama_init_from_model`.
    private func recordEstimate(path: String, context: LlamaContext, footprintBase: UInt64, metalCold: Bool, isReload: Bool) async {
        let r = context.loadReport
        var p = ContextInitParams()
        p.nCtx = r.nCtx; p.nBatch = r.nBatch; p.nUBatch = r.nUBatch
        p.cacheTypeK = r.cacheTypeK; p.cacheTypeV = r.cacheTypeV; p.flashAttn = r.flashAttn
        let geo = await Task.detached { ModelGeometry.read(path: path) }.value
        loadedGeometry = geo
        let est = MemoryEstimator.estimate(geometry: geo, weightsBytes: context.modelSizeBytes, params: p,
                                           anchorMB: ModelResolver.entry(for: (path as NSString).lastPathComponent)?.measuredLoadMB,
                                           metalCold: metalCold)
        // Actual = the whole load's phys_footprint growth (the `llm` component of the budget), not just the
        // llama_init_from_model part (`measuredResidentMB`, kept per key in ResidentMeasurements).
        let now = await MemoryBudget.settledFootprint()
        let actual = now > footprintBase ? now - footprintBase : 0
        let rep = LoadEstimateReport(estimateMB: MemoryBudget.mb(est.footprintBytes), actualMB: MemoryBudget.mb(actual),
                                     errorPercent: MemoryEstimator.errorPercent(estimateBytes: est.footprintBytes, actualBytes: actual),
                                     arch: geo?.arch ?? "?", source: est.source)
        // A reload after a background unload maps weights that are still page-cache warm: its growth is not a
        // load measurement, so it never replaces the estimate evidence of the real load.
        if !isReload { lastEstimate = rep }
        plannedFootprintBytes = ContextSizing.otherModelsBytes + (lastLoadOptions?.reserveBytes ?? 0) + est.footprintBytes
        logger.info("[mem] est=\(rep.estimateMB) actual=\(rep.actualMB) err=\(rep.errorPercent.map { String($0) } ?? "n/a")% arch=\(rep.arch) n_ctx=\(r.nCtx) n_ubatch=\(r.nUBatch) init_mb=\(r.measuredResidentMB) weights_mb=\(MemoryBudget.mb(est.weightsBytes))")
    }

    /// Picks the template for the loaded model from its GGUF (exact llama template, Jinja, sniffed preset,
    /// ChatML), each checked against the model's own tokenizer (R3-22), and persists the verdict.
    func selectGGUFTemplate() async {
        guard let meta = ggufMeta, let ctx = llamaContext else { return }
        let sel = await GGUFTemplateRenderer.select(meta: meta) { await ctx.tokenize($0, addSpecial: false).count }
        template = sel.template
        templateSelection = sel
        autoTemplate = true
        if let p = loadedPath { GGUFInfoStore.shared.saveVerdict(sel.verdict, path: p); onTemplateVerdict?((p as NSString).lastPathComponent, sel.verdict) }
        let known = ggufMeta?.chatTemplate.flatMap { GGUFTemplateRenderer.knownExact[GGUFTemplateRenderer.fingerprint($0)] } ?? "-"
        logger.info("[tmpl] auto id=\(sel.template.id) source=\(sel.source) known=\(known) ok=\(sel.verdict.ok) thinking_policy=\(String(describing: sel.template.thinkingPolicy))")
    }

    /// Puts the user's chosen preset (Settings > Brain) over the GGUF-derived template, if one is chosen.
    func applyUserTemplate() {
        guard let t = ChatTemplates.preset(userTemplateID) else { return }
        template = t
        autoTemplate = false
        logger.info("[tmpl] user preset id=\(t.id)")
    }

    /// Settings > Brain template choice: a preset id, or "" / "auto" for the model's own GGUF template.
    func chooseTemplate(_ id: String) async {
        if let t = ChatTemplates.preset(id) {
            userTemplateID = t.id
            template = t
            autoTemplate = false
            logger.info("[tmpl] user preset id=\(t.id)")
        } else {
            userTemplateID = ""
            autoTemplate = true
            if llamaContext != nil { await selectGGUFTemplate() } else { template = ChatTemplates.resolve(nil) }
        }
        BrainChange.post()
    }

    /// New conversation: the history-window hint belongs to the old one.
    func resetConversationState() { historyStart = 0; historyAnchor = nil; memoryPart = nil; lastTemplateTokens = 0; retainedID = nil; conversationStart = Date(); toolFormatCache = nil; dropBackgroundState() }

    func unloadModel() {
        NotificationCenter.default.post(name: .conversationSetupChanged, object: nil)
        loadGeneration += 1
        stopGeneration()
        visionPath = nil
        dropVision()
        llamaContext = nil
        historyStart = 0; historyAnchor = nil; lastTemplateTokens = 0; retainedID = nil
        ggufMeta = nil
        templateSelection = nil
        loadedPath = nil
        parkedForBackground = false   // nothing is left to reload
        lastBudgetCapture = nil
    }

    /// `llama_model_size` of the loaded model in bytes (0 when none is loaded).
    var modelSizeBytes: UInt64 { llamaContext?.modelSizeBytes ?? 0 }

    /// The loaded context (tests and later items that need direct access).
    var context: LlamaContext? { llamaContext }

    // MARK: Vision (V02)

    /// The libmtmd context for the loaded model's projector; nil = text only. Loaded after the LLM and freed
    /// before it unloads (swap, background park, rebuild, memory warning).
    private(set) var vision: VisionContext? { didSet { MemoryBudget.visionBytes = vision.map { UInt64($0.loadFootprintDeltaMB * 1_048_576) } ?? 0 } }
    /// The projector the caller asked for (kept across a background park and a memory-warning drop so it can be
    /// re-attached); nil after a model swap, a different model's projector is no use.
    private(set) var visionPath: String?
    private(set) var visionDroppedByWarning = false
    var isVisionLoaded: Bool { vision?.isLoaded == true }
    /// The encoded-image cache (harness `frame_stats`).
    var visionCacheStats: (count: Int, bytes: Int)? { vision?.cacheStats }

    /// Loads the projector at `mmprojPath` for the loaded model (V01 supplies the path). Replaces any projector
    /// already attached.
    func loadVision(mmprojPath: String) async throws {
        shedAwaitingReturn = nil
        guard let ctx = llamaContext else { throw VisionError.notLoaded }
        visionDropPending = false   // a stale deferred drop must not free the projector attached now
        vision = nil
        let v = try await ctx.attachVision(mmprojPath: mmprojPath)
        guard llamaContext === ctx else { v.free(); throw CancellationError() }   // the model was swapped meanwhile
        vision = v
        visionPath = mmprojPath
        visionDroppedByWarning = false
    }

    /// Frees the projector and forgets it.
    func unloadVision() async {
        visionPath = nil
        await dropVisionNow()
    }

    /// Re-attaches the remembered projector when it was dropped (memory warning); true when vision is ready.
    @discardableResult
    func ensureVision() async -> Bool {
        shedAwaitingReturn = nil
        visionDropPending = false
        if isVisionLoaded { return true }
        guard let p = visionPath, llamaContext != nil else { return false }
        let afterShed = visionDroppedByWarning
        do {
            try await loadVision(mmprojPath: p)
            if afterShed { logger.info("[vision] projector reloaded after a memory-warning shed ms=\(String(format: "%.0f", vision?.loadMs ?? 0))") }
            return true
        } catch {
            logger.error("[vision] reload failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Frees the mtmd context ON THE LLAMA ACTOR (after an encode/prefill in flight returns); the main actor never
    /// waits on mtmd. The remembered path stays for `ensureVision`.
    private func dropVisionNow() async {
        vision = nil
        await llamaContext?.freeVision()
    }

    /// Synchronous callers: forget the projector now (nothing can use it from here) and free it on the actor
    /// behind whatever the actor is doing; the queued free holds the context, so the model outlives it.
    private func dropVision() {
        vision = nil
        if let ctx = llamaContext { ctx.cancel(); trackContextWork(Task { await ctx.freeVision() }) }
    }

    /// A memory warning arrived mid-turn: the projector goes when the turn is over (a turn with images must not
    /// fail because of a warning).
    private var visionDropPending = false
    private func applyPendingVisionDrop() {
        guard visionDropPending, !isGenerating else { return }
        visionDropPending = false
        if isVisionLoaded {
            logger.warning("[vision] memory warning: projector freed after the turn")
            dropVision()
            visionDroppedByWarning = true
        }
    }

    /// Names the tokenizer that counted a message (`ChatMessage.tokenizer`): the loaded model file.
    var tokenizerID: String? { loadedPath.map { ($0 as NSString).lastPathComponent } }

    /// n_ctx actually loaded; with no model loaded, the size the active model will get (its user value or the automatic one).
    var contextTokens: Int {
        if let c = llamaContext { return c.contextSize }
        return contextParams.nCtx > 0 ? contextParams.nCtx : ModelFit.plannedContext(forModelID: SettingsStore.shared.activeModelID)
    }

    // MARK: - The budget (context plan 4.1)

    /// The parts of the last prompt, kept so the budget can be measured on demand (Settings, harness) without counting anything
    /// on the turn path.
    struct BudgetCapture {
        var systemText: String
        /// The memory block the prompt carried (with its separator) and what it took of the window.
        var memory = ""
        var memoryTokens = 0
        var toolSpecs: [ToolSpec]
        /// Tokens of the kept messages' text, of their images, and the texts of their rendered tool calls.
        var messageTokens: Int
        var imageTokens: Int
        var extraTexts: [String]
        /// Tokens of the newest user message.
        var incoming: Int
        /// The final prompt text (with the mood prefill), set once rendered.
        var prompt = ""
        /// Tokens of `prompt`, counted the first time a snapshot needs them.
        var promptTokens: Int?
    }
    private(set) var lastBudgetCapture: BudgetCapture?
    /// Called with the counts the provider had to make itself and the tokenizer that made them (the pipeline stores them on its messages).
    var onTokensCounted: (([(id: UUID, tokens: Int, content: String)], String) -> Void)?
    /// The last turn's message counts: texts tokenised now, and messages that carried their count (harness `budget_state`, tests).
    private(set) var lastMessageCounts = (tokenized: 0, cached: 0)

    /// The system block as the next prompt would carry it, from the current persona and tool settings.
    private func currentSystemText(tools: [ToolSpec], rules: [String]) -> String {
        let side = rules.isEmpty ? persona : persona + PromptComposer.separator + RulesBlock.render(rules)
        return ChatTemplates.sanitize(side) + PromptComposer.suffix(protectedSuffix, tools: tools)
    }

    /// The system block around a kept persona and a rules part, as the prompt carries it.
    private func systemText(persona p: String, rulesPart: String, tools: [ToolSpec]) -> String {
        ChatTemplates.sanitize(p + rulesPart) + PromptComposer.suffix(protectedSuffix, tools: tools)
    }

    /// The count in use: the loaded tokenizer's, else UTF-8 bytes (never fewer than the tokens).
    var tokenCounter: (String) -> Int {
        { [llamaContext] t in llamaContext?.tokenCountNow(t) ?? ContextBudget.estimate(t, charsPerToken: nil) }
    }

    /// The tool section's tokens and the template's overhead (role markers, the empty-think block, the `[mood:` prefill) for the current
    /// settings, measured now from the template with `count`: nothing is kept between asks, so a changed tool set or template is seen at once.
    private func promptTerms(tools: [ToolSpec], system: String, count: (String) -> Int) -> (tools: Int, template: Int) {
        let messages = [ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: "")]
        let plain = template.render(messages, addGenerationPrompt: true, thinking: thinking, tooling: nil)
        var toolTokens = 0
        if !tools.isEmpty {
            let with = template.render(messages, addGenerationPrompt: true, thinking: thinking, tooling: ToolPrompt(format: toolFormat(), tools: tools))
            toolTokens = max(0, count(with) - count(plain))
        }
        let stubbed = thinking == .off ? Self.stubbedPrompt(rendered: messages, stub: Self.moodPrefillStub, template: template, thinking: thinking, tooling: nil) : nil
        return (toolTokens, max(0, count(stubbed ?? plain) - count(system)))
    }

    /// THE rule selection of a prompt for `window` (`RulesBlock.select`): how many of the always-rules that are on go in, whole and in list
    /// order, next to the persona as it is cut without rules and the instruction, with what the window leaves after the reply reserve, the
    /// tools and the template. The prompt, `rul`, the harness, the editor and the remote request (with the remote window) all ask this.
    func ruleSelection(window n: Int, rules: [String]? = nil) -> Int {
        let texts = rules ?? alwaysRuleTexts
        guard !texts.isEmpty else { return 0 }
        let tools = promptTools.map(\.forLocal), count = tokenCounter
        let terms = promptTerms(tools: tools, system: systemText(persona: persona, rulesPart: "", tools: tools), count: count)
        let allowed = n - ContextBudget.replyReserve(sampling, thinking: thinking) - terms.tools - terms.template
        return RulesBlock.select(texts, persona: persona, allowed: allowed, count: count) { systemText(persona: $0, rulesPart: $1, tools: tools) }
    }

    /// Tokens the rendered tool section adds to a prompt with this system block: the template's whole tool section, wrapper
    /// text included, found as the difference between the same two-message prompt with and without the tools.
    func renderedToolTokens(_ tools: [ToolSpec], system: String, ctx: LlamaContext) async -> Int {
        guard !tools.isEmpty else { return 0 }
        let messages = [ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: "")]
        let with = template.render(messages, addGenerationPrompt: true, thinking: thinking, tooling: ToolPrompt(format: toolFormat(), tools: tools))
        let without = template.render(messages, addGenerationPrompt: true, thinking: thinking, tooling: nil)
        let withTokens = await ctx.tokenCount(with), withoutTokens = await ctx.tokenCount(without)
        return max(0, withTokens - withoutTokens)
    }

    /// The window is what the sent prompt holds: when the fitter dropped the oldest turns the window had kept, the window start moves past them, so
    /// the next prompt starts where this one did and `lastHistoryKept` is the number of messages in the prompt.
    func adoptFittedWindow(conversation: [ChatMessage], windowStart: Int, fit: PromptFitter.Output) {
        guard fit.droppedTurns > 0, let first = fit.turns.first else { return }
        let start = windowStart + first.source
        guard conversation.indices.contains(start) else { return }
        historyStart = start
        historyAnchor = "\(conversation[start].role)|\(conversation[start].content)"
        retainedID = conversation[start].sourceID
        lastHistoryKept = fit.turns.count
    }

    /// What the loaded template adds around each message (role markers): three messages' worth of framing over their own text, measured
    /// on the template, per message. nil with no model loaded.
    func perMessageTemplateTokens() async -> Int? {
        guard let ctx = llamaContext else { return nil }
        let base = [ChatMessage(role: .system, content: "x"), ChatMessage(role: .user, content: "x")]
        let more = base + [ChatMessage(role: .assistant, content: "x"), ChatMessage(role: .user, content: "x"), ChatMessage(role: .assistant, content: "x")]
        let one = await ctx.tokenCount(template.render(base, addGenerationPrompt: false, thinking: .off, tooling: nil))
        let three = await ctx.tokenCount(template.render(more, addGenerationPrompt: false, thinking: .off, tooling: nil))
        let text = await ctx.tokenCount("x")
        return max(0, (three - one) / 3 - text)
    }

    /// The budget of the loaded model for `window` (the local context by default; the remote window on the remote path).
    /// `sys`, `tools` and `R` come from the current settings; `T` is the last prompt's tokens minus its own system block, tool
    /// section and messages (before the first turn, the overhead of a one-message conversation). With no model loaded nothing can
    /// be tokenised and the counts are UTF-8 bytes (never fewer than the real tokens); `measured` is false then.
    func budgetSnapshot(window: Int? = nil) async -> (budget: ContextBudget, measured: Bool) {
        let n = window ?? contextTokens
        let reply = ContextBudget.replyReserve(sampling, thinking: thinking)
        let tools = promptTools.map(\.forLocal)
        let texts = alwaysRuleTexts
        let bareText = currentSystemText(tools: tools, rules: [])
        guard let ctx = llamaContext else {
            let est: (String) -> Int = { ContextBudget.estimate($0, charsPerToken: nil) }
            let used = ruleSelection(window: n)
            let bare = est(bareText)
            let withUsed = est(currentSystemText(tools: tools, rules: Array(texts[0..<used])))
            return (ContextBudget(window: n, system: bare, rules: withUsed - bare, reply: reply, rulesUsed: used, rulesTotal: texts.count), false)
        }
        let sys = await ctx.tokenCount(bareText)
        let toolTokens = await renderedToolTokens(tools, system: bareText, ctx: ctx)
        var c: BudgetCapture
        if let cap = lastBudgetCapture { c = cap } else {
            let probe = template.render([ChatMessage(role: .system, content: bareText), ChatMessage(role: .user, content: "")], addGenerationPrompt: true,
                                        thinking: thinking, tooling: tools.isEmpty ? nil : ToolPrompt(format: toolFormat(), tools: tools))
            c = BudgetCapture(systemText: bareText, toolSpecs: tools, messageTokens: 0, imageTokens: 0, extraTexts: [], incoming: 0, prompt: probe)
        }
        // What that prompt held, counted as it was then.
        let thenSys = c.systemText == bareText ? sys : await ctx.tokenCount(c.systemText)
        let thenTools = c.toolSpecs == tools && c.systemText == bareText ? toolTokens : await renderedToolTokens(c.toolSpecs, system: c.systemText, ctx: ctx)
        var extras = 0
        for t in c.extraTexts { extras += await ctx.tokenCount(t) }
        let total: Int
        if let known = c.promptTokens { total = known } else { total = await ctx.tokenCount(c.prompt) }
        if lastBudgetCapture != nil, lastBudgetCapture?.prompt == c.prompt { lastBudgetCapture?.promptTokens = total }
        let templateTokens = max(0, total - thenSys - thenTools - c.memoryTokens - c.messageTokens - extras)
        // The rules in the prompt (the one selection). `rul` is what they add to the system block (tokens with them less without), so
        // `sys + rul` is the block's real size.
        let used = ruleSelection(window: n)
        let rul = used == 0 ? 0 : max(0, ctx.tokenCountNow(currentSystemText(tools: tools, rules: Array(texts[0..<used]))) - sys)
        let budget = ContextBudget(window: n, system: sys, rules: rul, tools: toolTokens, memory: c.memoryTokens, reply: reply, template: templateTokens,
                                   history: c.messageTokens + c.imageTokens + extras, incoming: c.incoming, rulesUsed: used, rulesTotal: texts.count)
        return (budget, true)
    }

    // MARK: - Lifecycle (R2: backgrounding while generating)

    /// Synchronously aborts any in-flight prefill/decode, waits for the decode that is already on the GPU to
    /// return (Metal command buffers submitted after resign-active fail), then reports `.interrupted`.
    func willResignActive() {
        isInactive = true
        guard let ctx = llamaContext else { return }
        let wasGenerating = isGenerating
        let t0 = CFAbsoluteTimeGetCurrent()
        ctx.jobStop.set()   // a background job stops with the app (4.4)
        // Sticky abort: a turn still between `fitPrompt` and `completionInit` cannot re-arm it away.
        ctx.cancelState.suspend()
        generationTask?.cancel()
        let idle = ctx.cancelState.waitIdle(timeout: 2.0)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        lastResignWaitMs = ms
        lastResignIdle = idle
        resignCount += 1
        logger.info("[llm.gen] resign_active abort_wait_ms=\(String(format: "%.1f", ms)) idle=\(idle) generating=\(wasGenerating) id=\(activeSeq)")
        if wasGenerating { onInterrupted?() }
    }

    /// Recreates the llama context when a decode failed (the OS had revoked GPU access, which leaves the Metal
    /// context failing every later decode). Same weights/options; the template and metadata are kept. Never goes
    /// through `stopGeneration` (it would cancel the turn that is asking for the rebuild). Safe to call often.
    func rebuildContextIfFailed() async {
        if let t = rebuildTask { await t.value; return }
        guard let old = llamaContext, old.cancelState.hasFailed, !isInactive,
              let path = loadedPath, let opts = lastLoadOptions else { return }
        let task = Task { @MainActor in
            let t0 = CFAbsoluteTimeGetCurrent()
            logger.warning("[llm.local] rebuild after decode failure path=\((path as NSString).lastPathComponent)")
            await self.dropVisionNow()
            await old.releaseDeadContext()    // its KV and compute buffers go before the new context's exist
            self.llamaContext = nil           // frees the weights before the new context exists
            try? await Task.sleep(for: .milliseconds(150))
            do {
                let created = try await Task.detached { try LlamaContext.create(path: path, options: opts) }.value
                created.cancelState.resume()
                self.llamaContext = created
                self.configureJobs(created)
                self.prefixTurns = []
                self.rebuildCount += 1
                if self.visionPath != nil { await self.ensureVision() }
                logger.info("[llm.local] rebuild ok ms=\(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - t0) * 1000)) count=\(self.rebuildCount)")
            } catch {
                self.error = "Model rebuild failed: \(error.localizedDescription)"
                logger.error("[llm.local] rebuild failed: \(error.localizedDescription)")
            }
        }
        rebuildTask = task
        await task.value
        rebuildTask = nil
    }

    /// D05: unload on `.background`, ONLY after `willResignActive` aborted and waited for the in-flight decode (Metal
    /// command buffers submitted after resign-active fail). If the decode did not go idle in time the model stays
    /// resident this time (never free weights under a running graph).
    func parkForBackground() {
        guard let ctx = llamaContext, !parkedForBackground, loadedPath != nil, lastLoadOptions != nil else { return }
        guard lastResignIdle else {
            logger.warning("[llm.local] background unload skipped: decode not idle")
            return
        }
        let before = MemoryBudget.footprint()
        let freed = ctx.modelSizeBytes
        let ckMB = MemoryBudget.mb(MemoryBudget.llmCheckpointBytes)
        stopGeneration()
        dropVision()   // the projector first: it points at the model about to be freed
        llamaContext = nil
        prefixTurns = []
        historyStart = 0; historyAnchor = nil; lastTemplateTokens = 0; retainedID = nil
        MemoryBudget.llmCheckpointBytes = 0
        parkedForBackground = true
        backgroundUnloads += 1
        lastParkFreedMB = MemoryBudget.mb(freed)
        onResidency?(.parked)
        logger.info("[mem] background unload freed_weights_mb=\(lastParkFreedMB) checkpoint_mb=\(ckMB) footprint_before_mb=\(MemoryBudget.mb(before))")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            logger.info("[mem] background unload settled footprint_mb=\(MemoryBudget.mb(MemoryBudget.footprint()))")
        }
    }

    /// A reload starts from what was asked for (the size decided when the model loaded), never
    /// from anything else.
    nonisolated static func optionsForReload(requested: LlamaLoadOptions?, loaded: LlamaLoadOptions?) -> LlamaLoadOptions? { requested ?? loaded }

    /// Re-creates the context after a background unload; the elapsed ms (foreground to ready) is
    /// `[llm.local] reload ms=` and must stay within `reloadBudgetMs`.
    func reloadAfterBackground() {
        guard parkedForBackground, reloadTask == nil, let path = loadedPath, let opts = Self.optionsForReload(requested: lastRequestedOptions, loaded: lastLoadOptions) else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        SettingsStore.shared.beginOverrideLoad(modelID: (path as NSString).lastPathComponent)   // a reload runs the same size: same marker
        onResidency?(.reloading)
        reloadTask = Task { @MainActor in
            defer { reloadTask = nil }
            do {
                try await loadModel(path: path, options: opts, isReload: true)
                parkedForBackground = false
                if visionPath != nil { await ensureVision() }
                lastReloadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                reloadCount += 1
                onResidency?(.resident)
                logger.info("[llm.local] reload ms=\(String(format: "%.0f", lastReloadMs)) resident=false within_budget=\(lastReloadMs <= Self.reloadBudgetMs) footprint_mb=\(MemoryBudget.mb(MemoryBudget.footprint()))")
            } catch {
                self.error = "Model reload failed: \(error.localizedDescription)"
                onResidency?(.failed(error.localizedDescription))
                logger.error("[llm.local] reload failed: \(error.localizedDescription)")
            }
        }
    }

    /// `didReceiveMemoryWarning`: nothing is unloaded. The warning is the system's: a process inside its design point (`WarningShedding.plannedAvailable`)
    /// frees nothing. Beyond it, only the distance beyond is freed, the set that costs least to rebuild (`WarningShedding.plan`): the projector
    /// (reloaded on demand, the window untouched) before any checkpoint, the rolling checkpoint (a whole-window re-read) last.
    /// Decided when the context is free (behind a turn in flight), from the distance then.
    func handleMemoryWarning() {
        guard let ctx = beginWarning() else { return }
        // A warning while a turn runs, or in the seconds after it while its buffers are let go, is judged on the footprint the turn settles to
        // (the state `SettledExtra` records), not on the turn's peak: read at the peak, the buffers alone look like excess and the system
        // checkpoint is dropped. The settle reading that records the extra is the one that triggers the shed (`runDeferredWarning`).
        if isGenerating || settlePending { warningDeferred = true; return }
        trackContextWork(Task { @MainActor in await shedForWarning(ctx) })
    }

    /// A warning that arrived while a turn was running or settling, decided once that turn has settled (or ended without a settle reading).
    private var warningDeferred = false
    private var settleTurn: UInt64?
    private var settlePending: Bool { settleTurn == turnSeq }
    #if DEBUG
    /// Harness: the settle reading of the last turn is still being taken.
    var debugSettlePending: Bool { settlePending }
    #endif
    private func runDeferredWarning() {
        guard warningDeferred, !isGenerating, !settlePending else { return }
        warningDeferred = false
        guard let ctx = llamaContext else { return }
        trackContextWork(Task { @MainActor in await shedForWarning(ctx) })
    }

    /// The same warning, run to its end (harness): the shed decided, applied, and the projector's free finished.
    func handleMemoryWarningAndWait() async {
        guard let ctx = beginWarning() else { return }
        await shedForWarning(ctx)
        await drainContextWork()
    }

    private func beginWarning() -> LlamaContext? {
        memoryWarnings += 1
        let nCtx = llamaContext?.contextSize ?? contextParams.nCtx
        lastWarningDroppedMB = 0
        lastWarningShed = []
        lastWarningDetail = [:]
        lastWarningFootprintMB = MemoryBudget.mb(MemoryBudget.footprint())
        lastWarningAvailableMB = MemoryBudget.mb(MemoryBudget.available())
        lastWarningProjectorLoaded = isVisionLoaded
        logger.warning("[mem] warning footprint_mb=\(lastWarningFootprintMB) available_mb=\(lastWarningAvailableMB) n_ctx=\(nCtx)")
        return llamaContext
    }

    /// The key of the settled extra for the model loaded now, in the state it is in now.
    /// What the last shed freed that the system has not handed back yet (`PendingReturn`). Cleared when a turn starts and when the projector is
    /// loaded again (both use the memory the shed freed), and by `pendingReturnBytes` once the footprint is back at its value at the shed.
    private(set) var shedAwaitingReturn: PendingReturn?
    private func pendingReturnBytes() -> UInt64 {
        guard let p = shedAwaitingReturn else { return 0 }
        let pending = p.pending(footprintNow: MemoryBudget.footprint())
        if pending == 0 { shedAwaitingReturn = nil }
        return pending
    }
    /// A turn is starting: what a shed freed is about to be used.
    func turnStarting() { shedAwaitingReturn = nil }
    /// Test seam: what a shed left pending.
    func debugSetShedAwaitingReturn(_ p: PendingReturn?) { shedAwaitingReturn = p }

    private var settledExtraKey: String? {
        guard let name = tokenizerID, let n = llamaContext?.contextSize else { return nil }
        // the file's size is part of the key: another file under the same name is another model
        let size = loadedPath.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? UInt64) ?? nil } ?? 0
        return SettledExtra.key(model: "\(name)#\(size)", nCtx: n, projectorLoaded: isVisionLoaded)
    }

    /// The settled extra recorded during this load, per key: a later recording in the same load can only raise it to the largest settled value shown (`SettledExtra.merged`); a load
    /// (first load, reload, another model file) starts with none, so its first recording replaces what an earlier load stored.
    private var settledThisLoad: [String: Int64] = [:]
    var settledDefaults: UserDefaults = .standard
    /// What each recording observed and what was kept (at most 16, oldest first): harness evidence.
    private(set) var settledLog: [[String: Any]] = []

    /// After a completed turn: what the process holds beyond the plan and its checkpoints, for the current state (`SettledExtra`). Read once the
    /// footprint has settled (`MemoryBudget.settledFootprintIfStable`: the buffers of the turn and of the speech are let go within seconds of its end, so
    /// the footprint at the turn's end is a peak, not the state the app settles to); dropped when another turn started or the model changed meanwhile.
    private func recordSettledExtraAfterSettle(_ ctx: LlamaContext, turn: UInt64) {
        // The context is held weakly: this task outlives the turn by the settle wait, and a swap or unload in that time must free the old context
        // before the new one is created, not when the wait ends.
        settleTurn = turn
        Task { @MainActor [weak self, weak ctx] in
            let settled = await MemoryBudget.settledFootprintIfStable()   // nil: it never settled, so there is no settled state to record
            defer { if let self { self.settlePendingEnded(turn: turn) } }
            guard let settled, let self, let ctx, !self.isGenerating, self.turnSeq == turn, self.llamaContext === ctx, self.plannedFootprintBytes > 0, let key = self.settledExtraKey else { return }
            let ck = UInt64(await ctx.checkpointBytes)
            self.applySettledReading(settled, checkpoints: ck, key: key)
        }
    }

    /// The settle reading of `turn` is over (recorded or dropped); a newer turn makes `settlePending` false by itself (`turnSeq` moved on).
    private func settlePendingEnded(turn: UInt64) {
        if settleTurn == turn { settleTurn = nil }
        runDeferredWarning()
    }

    /// What the settle task does with its reading: nothing when it never stabilised; otherwise the extra it shows is kept for `key`.
    func applySettledReading(_ settled: UInt64?, checkpoints: UInt64, key: String) {
        guard let settled else { return }
        let p = pendingReturnBytes()
        settle(SettledExtra.observed(footprint: settled > p ? settled - p : 0, plannedFootprint: plannedFootprintBytes, checkpoints: checkpoints), key: key)
    }

    /// Keeps the largest settled extra of the load for `key` and stores it.
    func settle(_ extra: Int64, key: String) {
        let kept = SettledExtra.merged(previous: settledThisLoad[key], observed: extra)
        settledThisLoad[key] = kept
        settledLog.append(["key": key, "observedMB": Double(extra) / 1_048_576, "keptMB": Double(kept) / 1_048_576])
        if settledLog.count > 16 { settledLog.removeFirst() }
        SettledExtra.record(kept, key: key, defaults: settledDefaults)
        logger.info("[mem] settled extra_mb=\(Double(kept) / 1_048_576) observed_mb=\(Double(extra) / 1_048_576) key=\(key)")
    }
    func debugSettledExtra(key: String) -> Int64? { SettledExtra.read(key: key, defaults: settledDefaults) }
    func debugStartLoad() { settledThisLoad = [:] }

    private func shedForWarning(_ ctx: LlamaContext) async {
        do {
            let held = await ctx.checkpointSummary()
            // The background build goes on every warning (4.5: the side sequence and the job's progress are dropped, through `shedBuild()`); what it held
            // (its second context and its checkpoints) is given back, so the set below only covers the excess that is left.
            let buildBytes = UInt64(await ctx.buildSheddableBytes)
            dropBackgroundState()
            let ckBytes = held.checkpoints.reduce(UInt64(0)) { $0 + $1.bytes }
            let available = MemoryBudget.available(), footprint = MemoryBudget.footprint()
            let recorded = settledExtraKey.flatMap { SettledExtra.read(key: $0, defaults: settledDefaults) }
            let extra = recorded ?? 0
            let plannedAvail = WarningShedding.plannedAvailable(limitBytes: MemoryBudget.launchLimit, plannedFootprintBytes: plannedFootprintBytes, checkpointBytes: ckBytes, extraBytes: extra)
            let pending = pendingReturnBytes()
            let excess = WarningShedding.excess(availableBytes: available + pending, plannedAvailableBytes: plannedAvail, buildBytesDropped: buildBytes)
            let projector = isVisionLoaded ? MemoryBudget.visionBytes : 0
            // Losing the projector also loses the images it had encoded: re-encoding them costs their count times the last measured encode.
            let projectorSeconds = ((vision?.loadMs ?? 0) + Double(vision?.cacheStats.count ?? 0) * (vision?.lastEncodeMs ?? 0)) / 1000
            let plan = WarningShedding.plan(excess: excess, checkpoints: held.checkpoints, projectorBytes: projector,
                                            projectorRebuildSeconds: projectorSeconds, readTokensPerSecond: held.readTokensPerSecond)
            if !plan.dropCheckpoints.isEmpty {
                await ctx.discardCheckpoints(plan.dropCheckpoints)
                if llamaContext === ctx { MemoryBudget.llmCheckpointBytes = UInt64(await ctx.checkpointBytes) }
            }
            if plan.dropProjector {
                visionDropPending = true
                applyPendingVisionDrop()
            }
            if plan.freedBytes + buildBytes > 0 { shedAwaitingReturn = PendingReturn(footprintAtShed: footprint, bytes: plan.freedBytes + buildBytes + pending) }
            lastWarningDroppedMB = MemoryBudget.mb(plan.freedBytes - (plan.dropProjector ? projector : 0))
            lastWarningShed = (plan.dropProjector ? ["projector"] : []) + (buildBytes > 0 ? ["build"] : []) + plan.dropCheckpoints.map(\.rawValue).sorted()
            lastWarningDetail = ["shed": lastWarningShed, "shedMB": MemoryBudget.mb(plan.freedBytes), "excessMB": MemoryBudget.mb(excess),
                                 "limitMB": MemoryBudget.mb(MemoryBudget.launchLimit), "plannedAvailableMB": MemoryBudget.mb(plannedAvail),
                                 "availableMB": MemoryBudget.mb(available), "footprintMB": MemoryBudget.mb(footprint), "pendingReturnMB": MemoryBudget.mb(pending),
                                 "plannedFootprintMB": MemoryBudget.mb(plannedFootprintBytes), "checkpointMB": MemoryBudget.mb(ckBytes),
                                 "settledExtraMB": Double(extra) / 1_048_576, "settledExtraRecorded": recorded != nil,
                                 "projectorMB": MemoryBudget.mb(projector), "projectorRebuildSeconds": (projectorSeconds * 100).rounded() / 100,
                                 "rebuildSeconds": (plan.rebuildSeconds * 10).rounded() / 10, "readTokensPerSecond": held.readTokensPerSecond.rounded(),
                                 "checkpoints": held.checkpoints.map { ["kind": $0.kind.rawValue, "tokens": $0.tokens, "mb": MemoryBudget.mb($0.bytes)] as [String: Any] }]
            warningHistory.append(lastWarningDetail)
            if warningHistory.count > 16 { warningHistory.removeFirst() }
            logger.warning("[mem] warning shed excess_mb=\(MemoryBudget.mb(excess)) planned_available_mb=\(MemoryBudget.mb(plannedAvail)) available_mb=\(MemoryBudget.mb(available)) checkpoint_mb=\(MemoryBudget.mb(ckBytes)) extra_recorded=\(recorded != nil) shed=\(lastWarningShed.joined(separator: ",")) rebuild_s=\(String(format: "%.1f", plan.rebuildSeconds))")
        }
    }

    func didBecomeActive() {
        isInactive = false
        llamaContext?.cancelState.resume()
        if llamaContext?.cancelState.hasFailed == true { Task { @MainActor in await self.rebuildContextIfFailed() } }
        guard isBackgrounded else { return }
        isBackgrounded = false
        if parkedForBackground { reloadAfterBackground() } else { logger.info("[llm.local] reload ms=0 resident=true") }
    }

    // MARK: - Generation

    /// Token-only convenience over `streamResponse` using the sampling in force (tests, harness probes).
    /// A failure ends the stream silently; it is published in `error` and `[llm.gen] failed`.
    func generate(history: [ConversationMessage] = []) -> AsyncStream<String> {
        let events = streamResponse(messages: history.chatMessages, params: sampling)
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                do {
                    for try await e in events { if case .token(let t) = e { continuation.yield(t) } }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Generate a reply to `messages` (the latest user message last).
    /// A new call supersedes the previous one: the old stream is aborted and finishes without
    /// yielding another token, and the new stream only ever contains its own tokens.
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        startStream(messages: messages, params: params, tools: tools, prefix: nil, prefillOnly: false)
    }

    /// R02: answers the SAME reply from where another backend stopped. `prefix` is the clean text + accepted mood
    /// tags already emitted (cut at a word boundary); the assistant turn is opened with it and the model continues.
    /// The prefix is never re-emitted. Throws `ContinuationError.unsupported` (before any token) when the template
    /// cannot place it; the router then restarts the reply instead.
    func streamContinuation(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String) -> AsyncThrowingStream<LLMEvent, Error> {
        startStream(messages: messages, params: params, tools: tools, prefix: prefix, prefillOnly: false)
    }

    enum ContinuationError: Error, LocalizedError {
        case unsupported
        var errorDescription: String? { "The local template cannot continue a partial reply" }
    }

    /// Local prefill only (R02 hedge): fills the KV with the prompt (and `prefix`, for a continuation) and decodes
    /// nothing, so a fallback that follows reuses it (A07 prefix reuse). A newer request or `cancelWarm()` aborts it
    /// (the abort marks the KV dirty; the next use restores the system checkpoint, R3-14). Not used when the arch
    /// cannot isolate the prefix (recurrent: `supportsHedge` false).
    func warm(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec] = [], prefix: String? = nil) {
        guard supportsHedge, !isGenerating else { return }
        warming = true
        let s = startStream(messages: messages, params: params, tools: tools, prefix: prefix, prefillOnly: true)
        warmWaiter = Task { @MainActor [weak self] in
            do { for try await _ in s {} } catch {}
            self?.warming = false
        }
    }
    /// V05 pre-decode: while the user is still speaking, decode the history, the turn's header and its camera frames into a
    /// rolling checkpoint taken right before the user's words (`prefixHints.historyText`), so the turn itself only decodes the
    /// words. Works on the recurrent default model too: nothing is rolled back, the real prompt restores that checkpoint.
    /// `messages` must be what the turn will send, with an empty user text. The real turn never waits for it: it cancels one still
    /// running (`cancelWarm`) and restores the checkpoint the finished steps left.
    @discardableResult
    func preDecode(messages: [ChatMessage], params: SamplingParams) -> Bool {
        guard !isGenerating, !warming, llamaContext != nil, prefixReuseEnabled, !isInactive, !isBackgrounded else { return false }
        warming = true
        preDecodeCount += 1
        let s = startStream(messages: messages, params: params, tools: [], prefix: nil, prefillOnly: true)
        warmWaiter = Task { @MainActor [weak self] in
            do { for try await _ in s {} } catch {}
            self?.warming = false
        }
        return true
    }
    private(set) var preDecodeCount = 0

    /// Turn flow: while the user is still speaking, reads the prompt with the words that are settled so far (`messages` ends with a user message holding
    /// only those words), so the final transcript only adds the words after them: an attention model keeps the matching KV prefix, a recurrent one
    /// restores the checkpoint taken at the end of the settled words. What the prompt says is not touched, only when it is read. Never starts beside a
    /// turn or a pre-decode in flight; the real turn waits for it (`finishWarm`) instead of reading the same words again.
    @discardableResult
    func prefillPartial(messages: [ChatMessage], params: SamplingParams) -> Bool {
        guard !isGenerating, !warming, llamaContext != nil, prefixReuseEnabled, !isInactive, !isBackgrounded else { return false }
        warming = true
        partialPrefillCount += 1
        let s = startStream(messages: messages, params: params, tools: [], prefix: nil, prefillOnly: true, partialUser: true)
        warmWaiter = Task { @MainActor [weak self] in
            do { for try await _ in s {} } catch {}
            self?.warming = false
        }
        return true
    }
    private(set) var partialPrefillCount = 0

    /// Turn flow marks: when the model finished reading a turn's prompt and when it made its first token (monotonic ms, `FileLogSink.monotonicMs()`).
    enum TurnMark { case prefillDone(Double), firstToken(Double) }
    var turnMarks: ((TurnMark) -> Void)?
    private var warmWaiter: Task<Void, Never>?
    /// Waits for a hedge prefill in flight to finish, so a fallback that follows reuses it instead of aborting it.
    func finishWarm() async {
        guard warming, let w = warmWaiter else { return }
        await w.value
    }
    /// A hedge prefill is in flight.
    private(set) var warming = false
    private(set) var warmCount = 0
    func cancelWarm() {
        guard warming else { return }
        warming = false
        stopGeneration()
        logger.info("[llm.local] warm cancelled")
    }
    var supportsHedge: Bool { llamaContext?.supportsPrefixReuse == true && prefixReuseEnabled && !isInactive && !isBackgrounded }

    private func startStream(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String?, prefillOnly: Bool, decideOnly: Bool = false, partialUser: Bool = false) -> AsyncThrowingStream<LLMEvent, Error> {
        llamaContext?.jobStop.set()   // a turn (or a hedge prefill) never runs beside a background job (4.4)
        turnSeq += 1
        let seq = turnSeq
        let previous = generationTask
        if previous != nil, isGenerating {
            logger.info("[llm.gen] superseded id=\(activeSeq) by id=\(seq)")
            supersededCount += 1
            llamaContext?.cancel()
        }
        previous?.cancel()

        return AsyncThrowingStream { continuation in
            let task = Task { [weak self] in
                // Let the aborted predecessor unwind (the context actor serializes anyway; this keeps
                // ordering deterministic without blocking the caller).
                await previous?.value
                guard let self else { continuation.finish(); return }
                await self.run(seq: seq, messages: messages, params: params, tools: tools, prefix: prefix, prefillOnly: prefillOnly, decideOnly: decideOnly, partialUser: partialUser, continuation: continuation)
            }
            generationTask = task
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                // Consumer dropped the stream without stopGeneration(): stop producing for THIS turn only.
                Task { @MainActor in self?.streamTerminated(seq: seq) }
            }
        }
    }

    private func streamTerminated(seq: UInt64) {
        guard seq == activeSeq, isGenerating else { return }
        llamaContext?.cancel()
    }

    func cancel() { stopGeneration() }

    /// The text the local assistant turn is opened with (M03).
    static let moodPrefillStub = "[mood:"
    /// Test/harness override of the prefill switch; nil follows `debug.moodPrefill` (always on in Release).
    var moodPrefillOverride: Bool?
    var moodPrefillActive: Bool {
        if let o = moodPrefillOverride { return o }
        #if DEBUG
        return SettingsStore.shared.debug.moodPrefill
        #else
        return true
        #endif
    }

    private func run(seq: UInt64, messages: [ChatMessage], params: SamplingParams, tools offered: [ToolSpec] = [], prefix: String? = nil, prefillOnly: Bool = false, decideOnly: Bool = false, partialUser: Bool = false,
                     continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation) async {
        let tools = offered.map(\.forLocal)   // the wording tuned for the on-device model
        let renderTools = (tools.isEmpty ? promptTools : offered).map(\.forLocal)   // written into the prompt on every pass
        var failure: Error?
        defer { if let failure { continuation.finish(throwing: failure) } else { continuation.finish() } }
        defer { applyPendingVisionDrop() }
        guard seq == turnSeq else { return }   // superseded before it started
        await rebuildContextIfFailed()
        if let t = reloadTask { await t.value }   // a turn asked for during the foreground reload waits for it
        guard seq == turnSeq else { return }
        guard let ctx = llamaContext else { return }
        guard !isBackgrounded, !isInactive else {
            logger.warning("[llm.gen] skipped id=\(seq) reason=\(isInactive ? "inactive" : "backgrounded")")
            return
        }

        let turnStart = CFAbsoluteTimeGetCurrent()
        activeSeq = seq
        isGenerating = true
        turnStarting()
        response = ""
        tokensPerSecond = 0
        lastStopMatched = nil
        lastThinkStripped = 0
        error = nil
        if !prefillOnly { lastToolCallText = nil; lastToolPass = nil }

        // Fit the conversation to the window using the template's per-role framing (oldest history dropped,
        // persona tail truncated, never the protected suffix), then render the final prompt with the template.
        let template = self.template
        // A continuation skips reasoning: the reply is already under way.
        let thinking = prefix != nil ? ThinkingMode.off : self.thinking
        let stops = StopWords.collect(template: template) + params.stop
        logger.info("[tmpl] id=\(template.id) thinking=\(thinking.rawValue) stops=[\(stops.joined(separator: ","))]")
        // A leading system message replaces the persona for this call; the rest is the conversation, cut to
        // the voice history window (whole turns, oldest first, with hysteresis so the prefix stays stable).
        var conversation = messages
        var personaText = persona
        var rulesList = Array(alwaysRuleTexts.prefix(ruleSelection(window: ctx.contextSize)))
        if let first = conversation.first, first.role == .system {
            personaText = first.content
            rulesList = []   // that system message is the whole system text, rules (if any) included
            conversation.removeFirst()
        }
        // Images (V02): only the newest image set stays an image; with no projector they become text.
        if conversation.contains(where: { !$0.images.isEmpty }) {
            if await ensureVision() {
                conversation = ImageHistory.collapseOlder(conversation)
            } else {
                logger.warning("[vision] no projector loaded: images in this turn are dropped")
                conversation = ImageHistory.collapseAll(conversation)
            }
        }
        // Tools (V04d): the tool section and the history's calls and results are written in the model's own format. A history
        // that holds tool steps needs the format even on a pass that offers no tools (after a final result).
        let hasToolHistory = conversation.contains { $0.role == .tool || !$0.toolCalls.isEmpty || $0.toolCallText != nil }
        let format: (any ToolFormat)? = (!renderTools.isEmpty || hasToolHistory) ? toolFormat() : nil
        let tooling: ToolPrompt? = format.map { ToolPrompt(format: $0, tools: renderTools) }
        let imageCosts = await ctx.imageCosts(conversation.flatMap(\.images))
        func imageTokens(_ m: ChatMessage) -> Int { m.images.reduce(0) { $0 + (imageCosts[$1.id] ?? LlamaContext.imageFallbackTokens) } }
        // Only text without a count of this model's tokenizer is tokenised; the others carry theirs (`meta.tokens`).
        var tokenized = 0
        var fresh: [(id: UUID, tokens: Int, content: String)] = []
        let counts = await ContextBudget.messageTokens(conversation, tokenizer: tokenizerID, imageTokens: imageTokens,
                                                       count: { tokenized += 1; return await ctx.tokenCount($0) },
                                                       counted: { i, n in if let id = conversation[i].sourceID { fresh.append((id, n, conversation[i].content)) } })
        // A count made now (a new model's tokenizer, a message that came without one) goes back to the history: it is made once.
        if !fresh.isEmpty, let id = tokenizerID { onTokensCounted?(fresh, id) }
        if !prefillOnly { lastMessageCounts = (tokenized: tokenized, cached: conversation.count - tokenized) }
        var hint = 0
        if historyStart > 0, historyStart < conversation.count,
           historyAnchor == "\(conversation[historyStart].role)|\(conversation[historyStart].content)" {
            hint = historyStart
        }
        // The cells were lost (a launch, a reload, a warning): the first reply reads the step-form prompt, the system block, the memory block and
        // the exchanges no note covers (4.4). Otherwise the window start stays where the last prompt put it.
        if memory?.enabled == true, !prefillOnly, prefix == nil, await ctx.jobResident(.live) == 0 {
            hint = stepFormStart(conversation: conversation, from: hint)
            memoryPart = nil
        }
        // The budget terms of this prompt, measured (context plan 4.1): the history room `H` is what is left of the loaded context.
        let sysText = ChatTemplates.sanitize(rulesList.isEmpty ? personaText : personaText + PromptComposer.separator + RulesBlock.render(rulesList))
            + PromptComposer.suffix(protectedSuffix, tools: renderTools)
        let sysTokens = await ctx.tokenCount(sysText)
        let toolTokens = await renderedToolTokens(renderTools, system: sysText, ctx: ctx)
        let prefixTokens = prefix == nil ? 0 : await ctx.tokenCount(prefix ?? "")
        let replyReserve = ContextBudget.replyReserve(params, thinking: thinking)
        let room = max(0, ctx.contextSize - sysTokens - toolTokens - replyReserve - prefixTokens - lastTemplateTokens)
        // The newest exchange, which the memory block never takes the room of (4.2).
        let newestExchange = conversation.lastIndex(where: { $0.role == .user }).map { counts[$0...].reduce(0, +) } ?? 0
        let memCost = memoryCost(persona: personaText, rules: rulesList, tools: renderTools, count: tokenCounter)
        var settledMemory = MemoryPart.empty
        func buildPrompt(room: Int) async -> Assembled {
            // The window and the memory block it brings settle together: `H` takes `mem` out, and `mem` depends on where the window starts.
            let settled = settleMemory(conversation: conversation, counts: counts, hint: hint, protectFrom: ImageHistory.newestImageIndex(conversation),
                                       roomBase: room, newest: newestExchange, snapshot: memoryPart, cost: memCost)
            settledMemory = settled.part
            return await Self.assemble(
                conversation: conversation, counts: counts, hint: settled.start, room: max(0, room - settled.part.tokens), persona: personaText, rules: rulesList,
                memory: settled.part.block.part, protectedSuffix: protectedSuffix,
                renderTools: renderTools, tooling: tooling, template: template, thinking: thinking,
                onWindow: { windowStart, kept in
                    // A pre-decode (prefillOnly) leaves the window state alone: the turn that follows computes it itself.
                    if !prefillOnly {
                        historyStart = windowStart
                        historyAnchor = windowStart < conversation.count ? "\(conversation[windowStart].role)|\(conversation[windowStart].content)" : nil
                        retainedID = conversation[windowStart].sourceID
                    }
                    lastHistoryKept = kept
                    if windowStart > 0 {
                        logger.info("[llm.history] window start=\(windowStart) kept=\(kept) of=\(conversation.count) room=\(room)")
                    }
                },
                reserve: { replyReserve + prefixTokens + toolTokens },
                imageTokens: { imageCosts[$0.id] ?? LlamaContext.imageFallbackTokens },
                fit: { await ctx.fitPrompt($0, reserve: $1) },
                limit: ctx.contextSize - replyReserve,
                promptTokens: { await ctx.promptTokenCount($0, addSpecial: template.addSpecial(forRendered: $0)) },
                finalPrompt: { rendered in
                    if let prefix {
                        return template.render(rendered + [ChatMessage(role: .assistant, content: prefix)],
                                               addGenerationPrompt: true, thinking: thinking, continueFinalAssistant: true, tooling: tooling)
                    }
                    guard self.moodPrefillActive, tools.isEmpty, thinking == .off else { return nil }
                    return Self.stubbedPrompt(rendered: rendered, stub: Self.moodPrefillStub, template: template, thinking: thinking, tooling: tooling)
                })
        }
        var built = await buildPrompt(room: room)
        // The first prompt of a conversation has no template tokens measured yet (or the previous prompt had fewer messages): while the fitter
        // has to drop turns the window kept, the window is chosen again with the template tokens this prompt measured, until the window is what
        // is sent. It terminates: each pass has a smaller room than the one before (it stops when the room no longer shrinks, which is the case
        // of a newest turn that alone does not fit).
        var usedRoom = room
        while built.fit.droppedTurns > 0 {
            var extraTokens = 0
            for t in built.fit.turns where !t.sizeExtra.isEmpty { extraTokens += await ctx.tokenCount(t.sizeExtra) }
            let keptSum = built.fit.turns.map { built.windowStart + $0.source }.filter { counts.indices.contains($0) }.reduce(0) { $0 + counts[$1] }
            lastTemplateTokens = max(0, built.tokens - sysTokens - toolTokens - settledMemory.tokens - keptSum - extraTokens)
            let next = max(0, ctx.contextSize - sysTokens - toolTokens - replyReserve - prefixTokens - lastTemplateTokens)
            guard next < usedRoom else { break }
            usedRoom = next
            built = await buildPrompt(room: next)
        }
        lastFitDropped = built.fit.droppedTurns
        if !prefillOnly { adoptFittedWindow(conversation: conversation, windowStart: built.windowStart, fit: built.fit) }
        let windowStart = built.windowStart, chat = built.chat, fit = built.fit, rendered = built.rendered
        let promptImages = rendered.flatMap(\.images)
        if !prefillOnly {
            // What the budget measures later (`budgetSnapshot`): the parts of this prompt, counted on demand, never on the turn path.
            let kept = fit.turns.map { windowStart + $0.source }.filter { counts.indices.contains($0) }
            // The template's tokens as this prompt held them: what the next turn's room takes out first.
            var extraTokens = 0
            for t in fit.turns where !t.sizeExtra.isEmpty { extraTokens += await ctx.tokenCount(t.sizeExtra) }
            // What the memory block really took: the fitter may have cut it below what was settled.
            let memoryTokens = fit.memory == settledMemory.block.part ? settledMemory.tokens : (fit.memory.isEmpty ? 0 : memCost(String(fit.memory.dropFirst(PromptComposer.separator.count))))
            lastTemplateTokens = max(0, built.tokens - sysTokens - toolTokens - memoryTokens - kept.reduce(0) { $0 + counts[$1] } - extraTokens)
            memoryPart = memory?.enabled == true ? settledMemory : nil
            lastBudgetCapture = BudgetCapture(
                systemText: fit.persona + fit.rules + fit.suffix, memory: fit.memory, memoryTokens: memoryTokens, toolSpecs: renderTools,
                messageTokens: kept.reduce(0) { $0 + counts[$1] - imageTokens(conversation[$1]) }, imageTokens: kept.reduce(0) { $0 + imageTokens(conversation[$1]) },
                extraTexts: fit.turns.map(\.sizeExtra).filter { !$0.isEmpty },
                incoming: conversation.last.map { $0.role == .user ? counts[counts.count - 1] : 0 } ?? 0)
        }
        var prompt = built.prompt
        // M03: force the first mood tag. The assistant turn is opened with `[mood:` (R3-21 sentinel cut, after the
        // empty-think block where the template has one) and the model continues it. Thinking ON skips it (the
        // reasoning has to come first); a template that cannot place it disables it (`[tmpl] prefill disabled`).
        var prefillStub: String?
        var firstPosition = false
        if let prefix {
            let withPrefix = template.render(rendered + [ChatMessage(role: .assistant, content: prefix)],
                                             addGenerationPrompt: true, thinking: thinking, continueFinalAssistant: true, tooling: tooling)
            // A template may trim the open turn's trailing whitespace; the model then simply starts with it.
            let placed = ChatTemplates.sanitize(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
            guard withPrefix.hasSuffix(placed) || withPrefix.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(placed) else {
                logger.warning("[llm.local] continuation unsupported reason=template")
                failure = ContinuationError.unsupported
                if seq == turnSeq { isGenerating = false }
                return
            }
            prompt = withPrefix
        } else if moodPrefillActive, !tools.isEmpty, thinking == .off {
            // First position of a tool-enabled pass (spec 4I): the prompt is prefilled as it is; the model's own top choice decides
            // between a call and the mood tag once it is in (below). Nothing is generated and undone.
            firstPosition = true
        } else if moodPrefillActive {
            if thinking == .off {
                if let withStub = Self.stubbedPrompt(rendered: rendered, stub: Self.moodPrefillStub, template: template, thinking: thinking, tooling: tooling) {
                    prompt = withStub; prefillStub = Self.moodPrefillStub
                }
                else { logger.warning("[mood] prefill disabled reason=template") }
            } else {
                logger.info("[mood] prefill skipped reason=thinking-on")
            }
        }
        let addSpecial = template.addSpecial(forRendered: prompt)
        lastPrompt = prompt
        if !prefillOnly { lastBudgetCapture?.prompt = prompt }
        let hints = ctx.trimsInPlace ? PrefixHints() : Self.prefixHints(template: template, rendered: rendered, thinking: thinking, tooling: tooling, userEnd: partialUser)
        if fit.droppedTurns > 0 || fit.personaTruncated || fit.newestTurnTruncated || fit.suffixTruncated {
            logger.warning("[llm.prefill] truncated dropped_turns=\(fit.droppedTurns) persona_truncated=\(fit.personaTruncated) newest_truncated=\(fit.newestTurnTruncated) suffix_truncated=\(fit.suffixTruncated) tokens=\(fit.tokens) n_ctx=\(ctx.contextSize)")
        }

        // Resigned while fitting: do not start (the sticky abort would also refuse the prefill).
        guard !isInactive, !Task.isCancelled, seq == turnSeq else {
            logger.info("[llm.gen] aborted_before_prefill id=\(seq) inactive=\(isInactive)")
            if seq == turnSeq { isGenerating = false; lastReason = GenerationReason.cancel.rawValue; lastTokenCount = 0; lastTurnID = seq }
            return
        }
        let startTime = CFAbsoluteTimeGetCurrent()
        var tokenCount = 0
        var thinkTokensUsed = 0
        var reason: GenerationReason = .cancel
        var budget = ReplyBudget(maxAnswer: params.maxTokens, thinkBudget: params.thinkBudget)
        var stoppedByStopWord = false
        var ttftMs: Double?
        var turnPrefix: PrefillStats?
        var live = ctx   // the context that reads this turn: the rebuilt one after a failed read
        do {
            // The context clears the KV, seeds a fresh sampler and re-arms the abort flag for this turn.
            // The context cap covers the answer AND the reasoning allowance; `budget` enforces each part.
            await live.setThreadOverride(speechYield != nil ? Self.speechThreadCap(for: live.loadReport) : nil)
            // First position of a tool-enabled pass: the mood stub is prefilled in the same batch and the model's top choice is read at
            // the last prompt token, before it, so a turn that makes no call pays nothing extra (the compact format, whose call and
            // stub share a first character, decides in two steps instead).
            let mergedStub: String? = (firstPosition && format.map { NativeToolCalling.sharedHead($0.callOpener, Self.moodPrefillStub).isEmpty } == true) ? Self.moodPrefillStub : nil
            func prefill(_ stub: String?) async throws -> PrefillStats {
                // The backend is in error state (the OS killed a GPU command buffer): the context is rebuilt and the read goes again once,
                // from the last good snapshot, instead of failing the turn.
                try await RecoveredRead.run(read: { try await readPrompt(stub) }, failedBackend: { live.cancelState.hasFailed }, recover: {
                    let dead = live
                    await rebuildContextIfFailed()
                    guard let fresh = llamaContext, fresh !== dead, !fresh.cancelState.hasFailed else { return false }
                    await fresh.adoptCheckpoints(from: dead)
                    live = fresh
                    await live.setThreadOverride(speechYield != nil ? Self.speechThreadCap(for: live.loadReport) : nil)
                    return true
                })
            }
            func readPrompt(_ stub: String?) async throws -> PrefillStats {
                try await live.completionInit(text: prompt, maxTokens: params.maxTokens + (thinking == .on ? params.thinkBudget : 0), addSpecial: addSpecial, sampling: params, reuse: prefixReuseEnabled, hints: hints, images: promptImages, stub: stub, opener: mergedStub != nil ? format?.callOpener : nil,
                                          banOpener: (tools.isEmpty && !renderTools.isEmpty) ? format?.callOpener : nil)
            }
            var stats = try await prefill(mergedStub)
            if !stats.cancelled { background.noteRead(cells: stats.tokens - stats.reused, ms: stats.ms) }   // `v` of the step arithmetic: measured from the first read
            if !stats.cancelled { measured[loadedPath ?? "", default: ReadMeasurements()].speed.add(tokens: stats.tokens - stats.reused, seconds: stats.ms / 1000) }
            if !prefillOnly { lastPrefix = stats }   // a pre-decode step is not the turn the harness reports on
            if !prefillOnly, !stats.cancelled { turnMarks?(.prefillDone(VoicePipeline.monotonicMs())) }
            turnPrefix = stats
            if prefillOnly, !stats.cancelled {
                await live.endGeneration(id: stats.id)
                warmCount += 1
                logger.info("[llm.local] warm done prefill_ms=\(String(format: "%.0f", stats.ms)) tokens=\(stats.tokens) mode=\(stats.mode.rawValue)")
                if seq == turnSeq { isGenerating = false }
                return
            }
            if decideOnly, !stats.cancelled {
                // Harness (`tool_decide`): the first-position decision of this prompt and nothing else.
                var report = ToolPassReport()
                if let format, !tools.isEmpty { _ = await decideFirstPosition(ctx: live, id: stats.id, format: format, threshold: NativeToolCalling.threshold(for: tools), merged: mergedStub != nil, report: &report) }
                lastToolPass = report
                await live.endGeneration(id: stats.id)
                if seq == turnSeq { isGenerating = false }
                return
            }
            if !stats.cancelled {
                // The prefilled stub is part of the reply as far as the consumer is concerned: the parser sees
                // `[mood:` + what the model continues with.
                if let stub = prefillStub { continuation.yield(.token(stub)); response += stub }
                // Tools (V04d): the pass's parser, the lazy call grammar, and the first-position decision.
                var toolPass: NativeToolPass?
                var report = ToolPassReport()
                if let format, !tools.isEmpty {
                    toolPass = NativeToolPass(format: format, tools: tools, thinking: thinking)
                    report.format = format.id
                }
                var firstDecision: (isCall: Bool, head: String, reprefill: Bool)?
                var abandoned = false   // the re-prefill after a call was cancelled: nothing more is generated, the turn ends below as any cancelled one
                // Without the stub in the prefill (the compact format), the grammar is armed first so the text written for the decision reaches it.
                func armGrammar() async {
                    guard let format, !tools.isEmpty else { return }
                    let spec = await Task.detached { NativeToolCalling.grammarSpec(format: format, tools: tools) }.value
                    if let spec { report.grammarArmed = await live.armToolGrammar(id: stats.id, spec) }
                    await live.setSpecialRender(NativeToolCalling.specialTexts(format))   // the opener must reach the parser even when no grammar armed
                }
                if mergedStub == nil { await armGrammar() }
                if firstPosition, let format {
                    let d = await decideFirstPosition(ctx: live, id: stats.id, format: format, threshold: NativeToolCalling.threshold(for: tools), merged: mergedStub != nil, report: &report)
                    firstDecision = d
                    if d.reprefill {
                        // A call: the stub is not part of this reply. Restore the checkpoint before it (the same mechanism a turn uses for
                        // its prefix) and prefill the rest of the prompt; the opener is then the model's own top choice.
                        stats = try await prefill(nil)
                        turnPrefix = stats; lastPrefix = stats
                        if stats.cancelled { abandoned = true } else { _ = await live.topChoice(id: stats.id, force: true) }
                    }
                }
                if mergedStub != nil, !abandoned { await armGrammar() }
                var decoder = Utf8StreamDecoder()
                var pipe = OutputPipeline(stops: stops, startInsideThink: ThinkFilter.promptEndsInsideThink(prompt))
                /// Decoder text -> stop matcher -> think filter -> tool parser -> consumer. Returns true when a stop string hit.
                func emit(_ raw: String, flush: Bool = false) -> Bool {
                    var out = pipe.feed(raw, flush: flush)
                    if toolPass != nil { out = toolPass!.feed(out) }
                    if flush, toolPass != nil { out += toolPass!.finish() }
                    if !out.isEmpty {
                        if ttftMs == nil { ttftMs = (CFAbsoluteTimeGetCurrent() - turnStart) * 1000; if !prefillOnly { turnMarks?(.firstToken(VoicePipeline.monotonicMs())) } }
                        continuation.yield(.token(out)); response += out
                    }
                    return pipe.stopped
                }
                if let d = firstDecision {
                    if d.isCall {
                        // The model opens a call: any text both openers share (the compact format's `[`) belongs to the call.
                        if !d.head.isEmpty { _ = emit(d.head) }
                    } else if !d.head.isEmpty {
                        continuation.yield(.token(d.head)); response += d.head
                    }
                }
                var yielded = 0.0
                while !Task.isCancelled, seq == turnSeq, !abandoned {
                    if let speechYield { yielded += await speechYield() }
                    guard !Task.isCancelled, seq == turnSeq else { break }
                    guard let token = await live.completionLoop(id: stats.id) else { break }
                    guard seq == turnSeq, !Task.isCancelled else { break }

                    tokenCount += 1
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime - yielded
                    let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0

                    // Byte-accurate (A03): only complete UTF-8 scalars are emitted; a scalar split across
                    // tokens waits in the decoder for its remaining bytes.
                    tokensPerSecond = tps
                    let text = decoder.append(token)
                    if !text.isEmpty, emit(text) {
                        stoppedByStopWord = true
                        lastStopMatched = pipe.matched
                        await live.endGeneration(id: stats.id)
                        break
                    }
                    switch budget.record(insideThink: pipe.think.isInsideThink) {
                    case .none: break
                    case .stop:
                        await live.endGeneration(id: stats.id, reason: .max)
                    case .forceClose:
                        // Unterminated think block over budget: close it in the model's own context so the
                        // answer follows, and in the filter so the reasoning stays hidden.
                        let tag = pipe.think.closeTag ?? "</think>"
                        let injected = await live.injectText(id: stats.id, "\n" + tag + "\n\n")
                        logger.info("[think] budget exceeded think_tokens=\(budget.think) budget=\(params.thinkBudget) force_closed=\(injected > 0)")
                        if injected > 0 { _ = emit("\n" + tag + "\n\n") } else { await live.endGeneration(id: stats.id, reason: .ctxFull) }
                    }
                }
                // A trailing partial scalar (model stopped mid-sequence) becomes one U+FFFD, never silence.
                if !Task.isCancelled, seq == turnSeq {
                    if !stoppedByStopWord { _ = emit(decoder.flush(), flush: true) }
                }
                thinkTokensUsed = budget.think
                if let toolPass, !Task.isCancelled, seq == turnSeq {
                    if stoppedByStopWord { _ = emit("", flush: true) }   // a stop string ended the pass: release what the parser holds
                    let st = await live.toolGrammarState
                    report.grammarTriggered = st.triggered
                    report.calls = toolPass.calls.count
                    lastToolPass = report
                    logger.info("[tool] pass format=\(report.format) first=\(report.firstTop.map { "\($0.debugDescription) call=\(report.firstWasCall == true)" } ?? "-") grammar=\(report.grammarArmed ? (st.triggered ? "triggered" : "armed") : "off") calls=\(toolPass.calls.count) dropped_after_call=\(toolPass.droppedAfterCall)")
                    if !toolPass.calls.isEmpty {
                        lastToolCallText = toolPass.rawCallText
                        continuation.yield(.toolCalls(toolPass.calls))
                    }
                }
                if seq == turnSeq {
                    lastThinkStripped = pipe.think.strippedChars
                    logger.info("[think] stripped chars=\(pipe.think.strippedChars) blocks=\(pipe.think.blocks)")
                    if let m = pipe.matched { logger.info("[tmpl] stop matched=\(m)") }
                }
            }
            reason = stoppedByStopWord ? .stop : (await live.lastReason ?? .cancel)
            if Task.isCancelled || seq != turnSeq { reason = .cancel }
        } catch {
            reason = .error
            failure = error
            if seq == turnSeq { self.error = error.localizedDescription }
            logger.error("[llm.gen] failed id=\(seq) error=\(error.localizedDescription)")
        }

        if let st = turnPrefix, seq == turnSeq, !st.cancelled {
            let ttft = ttftMs ?? -1
            lastTTFTms = ttft
            // A turn that read no recalled memory and answered from the start counts as a normal turn's first-word delay.
            let carriedRecall = messages.last(where: { $0.role == .user }).map { RecallBlock.carriesBlock($0.content) } ?? false
            if ttft > 0, prefix == nil, !prefillOnly, !carriedRecall { measured[loadedPath ?? "", default: ReadMeasurements()].delays.add(ttft / 1000) }
            let rec: [String: Any] = ["turn": seq, "mode": st.mode.rawValue, "reused": st.reused, "total": st.tokens,
                                      "prefillMs": st.ms, "ttftMs": ttft, "historyKept": chat.count]
            prefixTurns.append(rec)
            if prefixTurns.count > 64 { prefixTurns.removeFirst() }
            logger.info("[llm.prefix] mode=\(st.mode.rawValue) reused=\(st.reused)/\(st.tokens) ttft_ms=\(String(format: "%.0f", ttft)) prefill_ms=\(String(format: "%.0f", st.ms)) history=\(chat.count)")
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0
        let ckBytes = await live.checkpointBytes
        if llamaContext === live { MemoryBudget.llmCheckpointBytes = UInt64(ckBytes) }
        logger.info("[llm.gen] done id=\(seq) tokens=\(tokenCount) think_tokens=\(thinkTokensUsed) tps=\(String(format: "%.2f", tps)) reason=\(reason.rawValue)")
        if tokenCount > 0 { SettingsStore.shared.endOverrideLoad() }   // the model ran at its context size and answered
        if seq == turnSeq {
            // The settle reading is registered before the turn is marked over, so a deferred warning waits for it.
            if reason != .cancel && reason != .error && llamaContext === live { recordSettledExtraAfterSettle(live, turn: seq) }
            isGenerating = false
            lastReason = reason.rawValue
            lastTokenCount = tokenCount
            lastTurnID = seq
        }
    }

    /// A turn as the fitter sized it. The fitter's body of an assistant tool step is its spoken text plus the call markup (for sizing);
    /// the message keeps its spoken text only, because the call is rendered once, from `toolCallText` (or `toolCalls`), by the template.
    nonisolated static func fittedMessage(_ source: ChatMessage, body: String, keepImages: Bool) -> ChatMessage {
        var m = source
        if !(source.role == .assistant && (!source.toolCalls.isEmpty || source.toolCallText != nil)) { m.content = body }
        if !keepImages { m.images = []; m.frameCount = 0 }
        return m
    }

    /// What the model would do first on `messages` with `tools` on offer: write a call or the mood tag. Nothing is generated.
    func decideFirstPosition(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) async -> ToolPassReport? {
        lastToolPass = nil
        let s = startStream(messages: messages, params: params, tools: tools, prefix: nil, prefillOnly: false, decideOnly: true)
        do { for try await _ in s {} } catch { return nil }
        return lastToolPass
    }

    /// The first position of a tool-enabled reply (spec 4I): a call when the model's own probability of the call opener reaches the
    /// threshold (`NativeToolCalling.isCall`; the compact format, whose opener shares `[` with the stub, decides by its two-step top
    /// choice). A call returns `reprefill` (the stub prefilled with the prompt is dropped by prefilling again) and the opener is
    /// forced; otherwise `head` is the stub already in the context, or text written for it. Nothing the model generated is undone.
    private func decideFirstPosition(ctx: LlamaContext, id: UInt64, format: any ToolFormat, threshold: Double, merged: Bool = false,
                                     report: inout ToolPassReport) async -> (isCall: Bool, head: String, reprefill: Bool) {
        let stub = Self.moodPrefillStub, opener = format.callOpener
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { logger.info("[tool] first position decided ms=\(String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - t0) * 1000))") }
        guard let first = await ctx.topChoice(id: id) else { return (false, merged ? stub : "", false) }   // merged: the stub is in the context
        report.firstTop = first.piece
        report.pOpener = first.pOpener
        if merged {
            // The stub is already in the context (prefilled with the prompt); only a call has to undo it.
            let call = NativeToolCalling.isCall(p: first.pOpener, piece: first.piece, opener: opener, stub: stub, threshold: threshold)
            report.firstWasCall = call
            logTop(report)
            return call ? (true, "", true) : (false, stub, false)
        }
        let shared = NativeToolCalling.sharedHead(opener, stub)
        var head = ""
        var rest = opener
        if !shared.isEmpty, NativeToolCalling.startsCall(first.piece, opener: shared) {
            // The first token cannot tell the call from the mood tag (`[`): write what they share, then ask again.
            guard await ctx.injectText(id: id, shared) > 0 else { return (false, "", false) }
            head = shared
            rest = String(opener.dropFirst(shared.count))
            guard let second = await ctx.topChoice(id: id) else { return (false, head, false) }
            report.firstTop = first.piece + second.piece
            if NativeToolCalling.startsCall(second.piece, opener: rest) {
                _ = await ctx.topChoice(id: id, force: true, forceOpener: false)   // the second step of the compact format: its own top choice
                report.firstWasCall = true; logTop(report); return (true, head, false)
            }
        } else if NativeToolCalling.isCall(p: first.pOpener, piece: first.piece, opener: opener, stub: stub, threshold: threshold) {
            _ = await ctx.topChoice(id: id, force: true)   // the model writes the call: the opener, not a sample
            report.firstWasCall = true; logTop(report); return (true, "", false)
        }
        let remaining = String(stub.dropFirst(head.count))
        if await ctx.injectText(id: id, remaining) > 0 { head += remaining }
        else { logger.warning("[mood] first-position stub not placed (no room)") }
        report.firstWasCall = false
        logTop(report)
        return (false, head, false)
    }

    private func logTop(_ r: ToolPassReport) {
        logger.info("[tool] first position top=\((r.firstTop ?? "").debugDescription) p_opener=\(r.pOpener.map { String(format: "%.4f", $0) } ?? "-") call=\(r.firstWasCall == true)")
    }

    /// Rendered-text boundaries for the checkpoints (A07): everything before the FIRST user turn's content
    /// (persona + mood instruction = the system checkpoint) and before the LAST user turn's content (the
    /// clean-history checkpoint). Found by rendering with a marker in place of that user message, so the text is
    /// exactly what the real prompt contains. `LlamaContext` verifies each is a token-prefix of the prompt.
    nonisolated static func prefixHints(template: ChatTemplate, rendered: [ChatMessage], thinking: ThinkingMode, tooling: ToolPrompt? = nil, userEnd forceUserEnd: Bool = false) -> PrefixHints {
        let marker = "\u{E000}VLPREFIXMARK\u{E000}"
        func boundary(upTo i: Int) -> String? {
            var m = Array(rendered[0...i])
            m[i].content = marker
            let text = template.render(m, addGenerationPrompt: false, thinking: thinking, tooling: tooling)
            guard let r = text.range(of: marker) else { return nil }
            return String(text[..<r.lowerBound])
        }
        guard let first = rendered.firstIndex(where: { $0.role == .user }), let last = rendered.lastIndex(where: { $0.role == .user }) else { return PrefixHints() }
        // The system checkpoint never contains an image: it ends before the first user turn's media markers, so it
        // stays valid however the images change (continuous frames). Image-bearing prefixes are only ever the
        // rolling checkpoint (also for a single image turn: the next turn re-reads that image).
        var system = boundary(upTo: first)
        // Nor does it contain the frame hint (it sits in front of the frames of a continuous turn): the checkpoint must be the same
        // text whether or not the first user turn carries frames.
        if let t = system {
            let cuts = [t.range(of: MediaMarker.current)?.lowerBound, t.range(of: ChatTemplates.frameHintText)?.lowerBound].compactMap { $0 }
            if let c = cuts.min() { system = String(t[..<c]) }
        }
        let rolling = last != first || !rendered[first].images.isEmpty
        // V05 frames: the last user turn's own boundaries. `turnText` ends before its frames and their hint; `beforeLastFrameText`
        // keeps all but its newest frame (a turn with two frames or more).
        var turn: String?, preLast: String?
        let lastMsg = rendered[last]
        if lastMsg.images.count >= 1, last != first {
            var m = Array(rendered[0...last])
            m[last].images = []; m[last].frameCount = 0; m[last].content = marker
            if let r = template.render(m, addGenerationPrompt: false, thinking: thinking).range(of: marker) {
                turn = String(template.render(m, addGenerationPrompt: false, thinking: thinking)[..<r.lowerBound])
            }
        }
        // The turn up to its last frame, whatever the later frame is: the state the rolling pre-decode left (frames decoded while
        // the user spoke) and the one a turn with a new newest frame restores. the message keeps its `frameCount`, so it is the same message but for its last image.
        if lastMsg.frameCount >= 2, lastMsg.images.count >= 1 {
            var m = Array(rendered[0...last])
            m[last].images = Array(lastMsg.images.dropLast()); m[last].content = marker
            let text = template.render(m, addGenerationPrompt: false, thinking: thinking)
            if let r = text.range(of: marker) { preLast = String(text[..<r.lowerBound]) }
        }
        // T03.1: where the last user message's text ends, for a message that carries a recall block. The turn after it restores
        // that state and reads the reply only, not the block again. A message with pictures ends where its text ends, after its media markers.
        var userEnd: String?
        if forceUserEnd || RecallBlock.carriesBlock(lastMsg.content) {
            var m = Array(rendered[0...last])
            m[last].content += marker
            let text = template.render(m, addGenerationPrompt: false, thinking: thinking, tooling: tooling)
            if let r = text.range(of: marker) { userEnd = String(text[..<r.lowerBound]) }
        }
        return PrefixHints(systemText: system, historyText: rolling ? boundary(upTo: last) : nil, turnText: turn, beforeLastFrameText: preLast, userEndText: userEnd)
    }

    func stopGeneration() {
        // New epoch: the cancelled run can no longer publish tokens or its outcome. The task is kept so a
        // following `generate` still awaits it before starting.
        turnSeq += 1
        llamaContext?.cancel()
        generationTask?.cancel()
        isGenerating = false
    }

    var isModelLoaded: Bool {
        llamaContext != nil
    }
}
