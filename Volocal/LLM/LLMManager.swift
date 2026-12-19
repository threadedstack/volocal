import Foundation
import UIKit
import os

private let logger = VLog.logger("llm")

/// Manages LLM inference using llama.cpp via the LlamaContext actor.
@MainActor
final class LLMManager: ObservableObject {
    @Published var response: String = ""
    @Published var isGenerating: Bool = false
    @Published var error: String?
    @Published var tokensPerSecond: Double = 0

    private var llamaContext: LlamaContext?
    private var generationTask: Task<Void, Never>?
    /// Monotonic id of the newest `generate` call. Everything a task publishes is gated on it, so a
    /// superseded task can never touch `response`/`isGenerating` or yield into the new stream.
    private var turnSeq: UInt64 = 0
    private var activeSeq: UInt64 = 0
    private var isBackgrounded = false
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

    /// Called (on the MainActor) after the app resigned active and any in-flight decode was aborted.
    var onInterrupted: (() -> Void)?

    /// Generation parameters in force (A05). Voice defaults until a model recommendation (GGUF
    /// `general.sampling.*`) or the user (`setSampling`) changes them; A06 persists them per model.
    private(set) var sampling = SamplingParams.voiceDefault
    /// True once the user/harness chose the sampling: a model load no longer reseeds it from the GGUF.
    private(set) var samplingIsUserSet = false
    /// Context-creation parameters used by the next `loadModel` (A06 persists them per model).
    var contextParams = ContextInitParams()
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

    /// 'Reset to model defaults': the GGUF recommendation layered over the voice defaults.
    func resetSamplingToModelDefaults() {
        samplingIsUserSet = false
        setSampling(SamplingParams.voiceDefault.seeded(from: ggufMeta?.recommendedSampling ?? [:]), userSet: false)
    }
    /// Facts about the last context creation (n_ubatch, threads, KV types, retry, measured resident MB).
    var loadReport: ContextLoadReport? { llamaContext?.loadReport }

    /// Persona text. Truncated first when the system prompt cannot fit the window (R2). P01 replaces this.
    var persona = """
    You are Volocal, a helpful voice assistant running entirely on-device. \
    Keep responses concise and conversational — typically 1-3 sentences. \
    You're speaking out loud, so avoid markdown, code blocks, or lists. \
    Be friendly, direct, and natural.
    """
    /// Always-kept tail of the system prompt (the mood instruction, M01). Never truncated.
    var protectedSuffix = ""

    /// Chat template preset and thinking mode for this model (A04; A06/S02 make them settings, A04b adds
    /// GGUF/Jinja). Default: the Qwen3 preset with thinking off (empty think block), the shipped model's mode.
    var template: ChatTemplate = ChatTemplates.qwen3
    var thinking: ThinkingMode = .off
    /// True (default) = the template comes from the loaded GGUF (A04b) with no user choice; a user-chosen
    /// preset (`set_template`, S02) turns it off.
    var autoTemplate = true
    /// Metadata and template choice for the loaded GGUF (nil until a model with metadata is loaded).
    private(set) var ggufMeta: GGUFMetadata?
    private(set) var templateSelection: TemplateSelection?
    private var loadedPath: String?
    /// Stop strings in force (template + EOS), `[tmpl]` log and `state.llm`.
    var stopWords: [String] { StopWords.collect(template: template) }
    /// Think-block characters removed from the last turn (`[think] stripped chars=`).
    private(set) var lastThinkStripped = 0
    private(set) var lastStopMatched: String?
    private(set) var lastPrompt = ""

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willResignActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isBackgrounded = true }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func loadModel(path: String, contextSize: UInt32? = nil) async throws {
        var o = LlamaLoadOptions()
        o.params = contextParams
        if let contextSize { o.contextSize = contextSize }
        o.sampling = sampling
        try await loadModel(path: path, options: o)
    }

    /// `trusted` = the shipped default or a catalog model (R3-24): never permanently blocked by the sentinel.
    /// A bad verdict or a stale load sentinel makes the load retry ONCE with a smaller n_ctx/n_ubatch; a
    /// thrown error on the first trusted attempt is also retried once the same way. Untrusted files
    /// (imports) stay hard-blocked after 2 consecutive stale launches.
    func loadModel(path: String, options: LlamaLoadOptions, trusted: Bool = true) async throws {
        // Untrusted-file rule (A04b): structural validation and the cached, sentinel-guarded metadata read come
        // BEFORE the weights are loaded; a corrupt file never reaches the full llama load. Both run off the
        // MainActor.
        let meta = try await Task.detached { try GGUFInfoStore.shared.metadata(path: path, trusted: trusted) }.value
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
        var opts = base
        let sentinel = ModelSentinel.shared
        if trusted, sentinel.isBad(path) || sentinel.consecutive(path, op: "loading") >= 1 {
            opts = Self.reducedOptions(base)
            sentinel.clearVerdict(path: path)
            logger.warning("[llm.load] previous launch died loading this model: retry with n_ctx=\(opts.contextSize) n_ubatch=\(opts.nUBatch ?? 0)")
        }
        func attempt(_ o: LlamaLoadOptions) async throws -> LlamaContext {
            try await Task.detached { try sentinel.guarded(op: "loading", path: path, enforce: !trusted) { try LlamaContext.create(path: path, options: o) } }.value
        }
        do {
            llamaContext = try await attempt(opts)
        } catch where trusted && opts.contextSize == base.contextSize {
            let r = Self.reducedOptions(base)
            logger.warning("[llm.load] load failed (\(error.localizedDescription)): retry once with n_ctx=\(r.contextSize) n_ubatch=\(r.nUBatch ?? 0)")
            llamaContext = try await attempt(r)
        }
        if loadedPath != path { autoTemplate = true }   // a user-chosen preset belongs to the previous model
        ggufMeta = meta
        loadedPath = path
        if autoTemplate { await selectGGUFTemplate() }
    }

    nonisolated static func reducedOptions(_ o: LlamaLoadOptions) -> LlamaLoadOptions {
        var r = o
        r.contextSize = max(512, min(o.contextSize, 1024))
        r.nUBatch = min(o.nUBatch ?? 64, 64)
        r.nBatch = min(o.nBatch, 256)
        return r
    }

    /// Picks the template for the loaded model from its GGUF (exact llama template, Jinja, sniffed preset,
    /// ChatML), each checked against the model's own tokenizer (R3-22), and persists the verdict.
    func selectGGUFTemplate() async {
        guard let meta = ggufMeta, let ctx = llamaContext else { return }
        let sel = await GGUFTemplateRenderer.select(meta: meta) { await ctx.tokenize($0, addSpecial: false).count }
        template = sel.template
        templateSelection = sel
        autoTemplate = true
        if let p = loadedPath { GGUFInfoStore.shared.saveVerdict(sel.verdict, path: p) }
        logger.info("[tmpl] auto id=\(sel.template.id) source=\(sel.source) ok=\(sel.verdict.ok) thinking_policy=\(String(describing: sel.template.thinkingPolicy))")
    }

    func unloadModel() {
        stopGeneration()
        llamaContext = nil
        ggufMeta = nil
        templateSelection = nil
        loadedPath = nil
    }

    /// `llama_model_size` of the loaded model in bytes (0 when none is loaded).
    var modelSizeBytes: UInt64 { llamaContext?.modelSizeBytes ?? 0 }

    /// The loaded context (tests and later items that need direct access).
    var context: LlamaContext? { llamaContext }

    // MARK: - Lifecycle (R2: backgrounding while generating)

    /// Synchronously aborts any in-flight prefill/decode, waits for the decode that is already on the GPU to
    /// return (Metal command buffers submitted after resign-active fail), then reports `.interrupted`.
    func willResignActive() {
        isInactive = true
        guard let ctx = llamaContext else { return }
        let wasGenerating = isGenerating
        let t0 = CFAbsoluteTimeGetCurrent()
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

    func didBecomeActive() {
        isInactive = false
        llamaContext?.cancelState.resume()
        guard isBackgrounded else { return }
        isBackgrounded = false
        // The model stays resident until D05 adds unload-on-background, so "reload" costs nothing.
        logger.info("[llm.local] reload ms=0 resident=true")
    }

    // MARK: - Generation

    /// Generate response from conversation history.
    /// History should already contain the latest user message.
    /// A new call supersedes the previous one: the old stream is aborted and finishes without
    /// yielding another token, and the new stream only ever contains its own tokens.
    func generate(history: [ConversationMessage] = []) -> AsyncStream<String> {
        turnSeq += 1
        let seq = turnSeq
        let previous = generationTask
        if previous != nil, isGenerating {
            logger.info("[llm.gen] superseded id=\(activeSeq) by id=\(seq)")
            supersededCount += 1
            llamaContext?.cancel()
        }
        previous?.cancel()
        let params = sampling

        return AsyncStream { continuation in
            let task = Task { [weak self] in
                // Let the aborted predecessor unwind (the context actor serializes anyway; this keeps
                // ordering deterministic without blocking the caller).
                await previous?.value
                guard let self else { continuation.finish(); return }
                await self.run(seq: seq, history: history, params: params, continuation: continuation)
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

    private func run(seq: UInt64, history: [ConversationMessage], params: SamplingParams,
                     continuation: AsyncStream<String>.Continuation) async {
        defer { continuation.finish() }
        guard seq == turnSeq else { return }   // superseded before it started
        guard let ctx = llamaContext else { return }
        guard !isBackgrounded, !isInactive else {
            logger.warning("[llm.gen] skipped id=\(seq) reason=\(isInactive ? "inactive" : "backgrounded")")
            return
        }

        activeSeq = seq
        isGenerating = true
        response = ""
        tokensPerSecond = 0
        lastStopMatched = nil
        lastThinkStripped = 0
        error = nil

        // Fit the conversation to the window using the template's per-role framing (oldest history dropped,
        // persona tail truncated, never the protected suffix), then render the final prompt with the template.
        let template = self.template
        let thinking = self.thinking
        let stops = StopWords.collect(template: template) + params.stop
        logger.info("[tmpl] id=\(template.id) thinking=\(thinking.rawValue) stops=[\(stops.joined(separator: ","))]")
        let chat = history.map { ChatMessage(role: $0.role == .user ? .user : .assistant, content: $0.text) }
        let fit = await ctx.fitPrompt(
            template.fitInput(persona: persona, protectedSuffix: protectedSuffix, history: chat, thinking: thinking),
            maxTokens: params.maxTokens + (thinking == .on ? params.thinkBudget : 0))
        let keptRoles = chat.suffix(fit.turns.count).map(\.role)
        var rendered: [ChatMessage] = [ChatMessage(role: .system, content: fit.persona + fit.suffix)]
        for (i, t) in fit.turns.enumerated() {
            rendered.append(ChatMessage(role: i < keptRoles.count ? keptRoles[i] : .user, content: t.body))
        }
        let prompt = template.render(rendered, addGenerationPrompt: true, thinking: thinking)
        let addSpecial = template.addSpecial(forRendered: prompt)
        lastPrompt = prompt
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
        do {
            // The context clears the KV, seeds a fresh sampler and re-arms the abort flag for this turn.
            // The context cap covers the answer AND the reasoning allowance; `budget` enforces each part.
            let stats = try await ctx.completionInit(text: prompt, maxTokens: params.maxTokens + (thinking == .on ? params.thinkBudget : 0), addSpecial: addSpecial, sampling: params)
            if !stats.cancelled {
                var decoder = Utf8StreamDecoder()
                var pipe = OutputPipeline(stops: stops, startInsideThink: ThinkFilter.promptEndsInsideThink(prompt))
                /// Decoder text -> stop matcher -> think filter -> consumer. Returns true when a stop string hit.
                func emit(_ raw: String, flush: Bool = false) -> Bool {
                    let out = pipe.feed(raw, flush: flush)
                    if !out.isEmpty { continuation.yield(out); response += out }
                    return pipe.stopped
                }
                while !Task.isCancelled, seq == turnSeq {
                    guard let token = await ctx.completionLoop(id: stats.id) else { break }
                    guard seq == turnSeq, !Task.isCancelled else { break }

                    tokenCount += 1
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0

                    // Byte-accurate (A03): only complete UTF-8 scalars are emitted; a scalar split across
                    // tokens waits in the decoder for its remaining bytes.
                    tokensPerSecond = tps
                    let text = decoder.append(token)
                    if !text.isEmpty, emit(text) {
                        stoppedByStopWord = true
                        lastStopMatched = pipe.matched
                        await ctx.endGeneration(id: stats.id)
                        break
                    }
                    switch budget.record(insideThink: pipe.think.isInsideThink) {
                    case .none: break
                    case .stop:
                        await ctx.endGeneration(id: stats.id, reason: .max)
                    case .forceClose:
                        // Unterminated think block over budget: close it in the model's own context so the
                        // answer follows, and in the filter so the reasoning stays hidden.
                        let tag = pipe.think.closeTag ?? "</think>"
                        let injected = await ctx.injectText(id: stats.id, "\n" + tag + "\n\n")
                        logger.info("[think] budget exceeded think_tokens=\(budget.think) budget=\(params.thinkBudget) force_closed=\(injected > 0)")
                        if injected > 0 { _ = emit("\n" + tag + "\n\n") } else { await ctx.endGeneration(id: stats.id, reason: .ctxFull) }
                    }
                }
                // A trailing partial scalar (model stopped mid-sequence) becomes one U+FFFD, never silence.
                if !Task.isCancelled, seq == turnSeq {
                    if !stoppedByStopWord { _ = emit(decoder.flush(), flush: true) }
                }
                thinkTokensUsed = budget.think
                if seq == turnSeq {
                    lastThinkStripped = pipe.think.strippedChars
                    logger.info("[think] stripped chars=\(pipe.think.strippedChars) blocks=\(pipe.think.blocks)")
                    if let m = pipe.matched { logger.info("[tmpl] stop matched=\(m)") }
                }
            }
            reason = stoppedByStopWord ? .stop : (await ctx.lastReason ?? .cancel)
            if Task.isCancelled || seq != turnSeq { reason = .cancel }
        } catch {
            reason = .error
            if seq == turnSeq { self.error = error.localizedDescription }
            logger.error("[llm.gen] failed id=\(seq) error=\(error.localizedDescription)")
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0
        logger.info("[llm.gen] done id=\(seq) tokens=\(tokenCount) think_tokens=\(thinkTokensUsed) tps=\(String(format: "%.2f", tps)) reason=\(reason.rawValue)")
        if seq == turnSeq {
            isGenerating = false
            lastReason = reason.rawValue
            lastTokenCount = tokenCount
            lastTurnID = seq
        }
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
