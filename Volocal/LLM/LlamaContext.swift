import Foundation
import LlamaSwift
import Accelerate

private let logger = VLog.logger("llm")

// MARK: - Batch Helpers (from official llama.cpp SwiftUI example)

private func llama_batch_clear(_ batch: inout llama_batch) {
    batch.n_tokens = 0
}

/// Appends one token. Returns false (and writes nothing) when the batch is already full.
@discardableResult
private func llama_batch_add(
    _ batch: inout llama_batch,
    capacity: Int,
    _ id: llama_token,
    _ pos: llama_pos,
    _ seq_ids: [llama_seq_id],
    _ logits: Bool
) -> Bool {
    let i = Int(batch.n_tokens)
    guard i < capacity else { return false }
    batch.token[i] = id
    batch.pos[i] = pos
    batch.n_seq_id[i] = Int32(seq_ids.count)
    for j in 0..<seq_ids.count {
        batch.seq_id[i]![j] = seq_ids[j]
    }
    batch.logits[i] = logits ? 1 : 0
    batch.n_tokens += 1
    return true
}

// MARK: - Cancellation / decode gate

/// Whether the model's cache refuses a partial `seq_rm` (readable from any thread: the provider decides on prefix hints with it).
final class TrimState: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var refused: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func refuse() { lock.lock(); flag = true; lock.unlock() }
}

/// A `llama_state_seq_get_data` snapshot of sequence 0 after exactly `tokens` prompt tokens, keyed by the hash of
/// that token prefix (A07).
struct StateCheckpoint: Sendable {
    let tokens: Int
    let hash: UInt64
    let data: [UInt8]
    /// `nPast` (positions) at the snapshot: differs from `tokens` once an image precedes it (M-RoPE). 0 = same as `tokens`.
    var positions: Int = 0
    /// Milliseconds the copy out of the context took (`llama_state_seq_get_data`).
    var copyMs: Double = 0
    var megabytes: Double { Double(data.count) / 1_048_576 }

    /// FNV-1a over the token ids of `tokens[0..<count]`.
    static func hash(_ tokens: [Int32], count: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for i in 0..<min(count, tokens.count) {
            var v = UInt32(bitPattern: tokens[i])
            for _ in 0..<4 { h = (h ^ UInt64(v & 0xff)) &* 0x100000001b3; v >>= 8 }
        }
        return h
    }
}

/// Thread-safe state shared between the `LlamaContext` actor and the outside world. `cancel()` must work
/// while the actor is busy inside `llama_decode`, so it cannot be an actor-isolated call. The abort flag is
/// read by the llama.cpp abort callback (CPU path only; Metal graphs are not abortable mid-flight, so the
/// design never depends on it: R3-23) and checked between every prefill chunk and every decode step.
final class LlamaCancelState: @unchecked Sendable {
    /// One condition guards the abort flag AND the in-flight count, so "abort, then wait idle" cannot race
    /// with "check flag, then start a decode": `enterDecode` refuses atomically once aborted.
    private let cond = NSCondition()
    private var aborted = false
    /// While suspended (app inactive) the abort is sticky: `rearm()` is a no-op, so a turn whose
    /// `completionInit` is already queued cannot erase a resign-active abort and prefill in the background.
    private var suspended = false
    private var cancelAt: UInt64 = 0
    private var inFlight = 0

    var isAborted: Bool { cond.lock(); defer { cond.unlock() }; return aborted }

    /// Sets the abort flag; remembers when, so the return latency can be logged.
    func abort() {
        cond.lock()
        if !aborted { cancelAt = DispatchTime.now().uptimeNanoseconds }
        aborted = true
        cond.unlock()
    }

    /// Clears the flag at the start of a turn. Callers sequence turns.
    func rearm() {
        cond.lock()
        if !suspended { aborted = false; cancelAt = 0 }
        cond.unlock()
    }

    /// Background work begins with no turn in flight: an abort left by an earlier cancel is cleared, a suspend stays.
    func beginJobs() { rearm() }

    /// Aborts and holds the abort until `resume()` (app resigned active).
    func suspend() {
        cond.lock()
        if !aborted { cancelAt = DispatchTime.now().uptimeNanoseconds }
        aborted = true
        suspended = true
        cond.unlock()
    }

    /// Lifts a `suspend()` and clears the abort (app became active again).
    func resume() {
        cond.lock(); suspended = false; aborted = false; cancelAt = 0; cond.unlock()
    }

    /// A real `llama_decode` failure (not a cancel). After the OS denied GPU access (decode submitted while the
    /// app was backgrounded) the Metal context keeps failing, so the provider rebuilds it (G1 #9).
    private var failed = false
    func markFailed() { cond.lock(); failed = true; cond.unlock() }
    var hasFailed: Bool { cond.lock(); defer { cond.unlock() }; return failed }

    var isSuspended: Bool { cond.lock(); defer { cond.unlock() }; return suspended }

    /// Milliseconds since `abort()` (0 when not aborted).
    var msSinceAbort: Double {
        cond.lock(); defer { cond.unlock() }
        guard aborted, cancelAt != 0 else { return 0 }
        return Double(DispatchTime.now().uptimeNanoseconds - cancelAt) / 1e6
    }

    /// Registers a decode about to start. Returns false (and registers nothing) when aborted.
    func enterDecode() -> Bool {
        cond.lock(); defer { cond.unlock() }
        guard !aborted else { return false }
        inFlight += 1
        return true
    }

    func exitDecode() {
        cond.lock(); inFlight -= 1; if inFlight <= 0 { cond.broadcast() }; cond.unlock()
    }

    /// Blocks until no `llama_decode` is in flight (or the timeout passes). Returns true when idle.
    @discardableResult
    func waitIdle(timeout: TimeInterval) -> Bool {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while inFlight > 0 {
            if !cond.wait(until: deadline) { return inFlight <= 0 }
        }
        return true
    }
}

// MARK: - Results

enum GenerationReason: String, Sendable {
    case eog, max, cancel, ctxFull = "ctx_full", error
    /// A stop string matched (A04 `StopWordMatcher`); the EOG token itself is `.eog`.
    case stop
}

/// How a prompt's KV state was prepared (A07, `[llm.prefix] mode=`).
enum PrefixMode: String, Sendable {
    /// Restored a `llama_state_seq_*` snapshot (system-only or rolling history) and prefilled only the tail.
    case checkpoint
    /// Kept the live KV prefix and `llama_memory_seq_rm`'d the divergent tail (non-recurrent models only).
    case seqRm = "seq_rm"
    /// Cleared the KV and prefilled the whole prompt.
    case full
}

/// Rendered-text prefixes the caller wants snapshotted while the prompt is prefilled (A07, R3-7). Each text
/// must be a token-prefix of the final prompt or it is ignored. `systemText` ends where the first user turn
/// begins (persona + mood instruction); `historyText` ends where the LAST user turn begins (clean history).
enum CheckpointKind: String, Sendable { case system, rolling, turn, beforeLastFrame, userEnd }

struct PrefixHints: Sendable, Equatable {
    var systemText: String?
    var historyText: String?
    /// V05: the start of the last user turn, before its camera frames (the checkpoint a turn whose frames changed restores).
    var turnText: String?
    /// V05: the last user turn up to its last frame (the checkpoint a turn whose newest frame changed restores).
    var beforeLastFrameText: String?
    /// T03.1: the end of the last user message's text (the last token of what the user said, recalled lines included). The
    /// turn after one whose message carried a recall block restores it and reads only the reply.
    var userEndText: String?
}

struct PrefillStats: Sendable {
    let id: UInt64
    let tokens: Int
    let chunks: Int
    let ms: Double
    let maxChunkMs: Double
    let cancelled: Bool
    var mode: PrefixMode = .full
    /// Prompt tokens NOT prefilled because their state was reused (restored checkpoint or kept KV prefix).
    var reused: Int = 0
    /// Of `tokens`, how many are image tokens (V02).
    var imageTokens: Int = 0
}

/// What `LlamaContext.create` did (harness `state.llm.context`, logs, tests).
struct ContextLoadReport: Sendable {
    var nCtx = 0
    var nBatch = 0
    var nUBatch = 0
    var nThreads = 0
    var nThreadsBatch = 0
    var nGpuLayers = 0
    var cacheTypeK = KVCacheType.f16
    var cacheTypeV = KVCacheType.f16
    var flashAttn = FlashAttnMode.auto
    /// True when the first `llama_init_from_model` failed and the single f16/auto retry produced the context.
    var retriedF16 = false
    /// `phys_footprint` growth across `llama_init_from_model` (R2; NOT `llama_state_get_size`).
    var measuredResidentMB = 0.0
    var vocabSize = 0

    var json: [String: Any] {
        ["nCtx": nCtx, "nBatch": nBatch, "nUBatch": nUBatch, "nThreads": nThreads, "nThreadsBatch": nThreadsBatch,
         "nGpuLayers": nGpuLayers, "cacheTypeK": cacheTypeK.rawValue, "cacheTypeV": cacheTypeV.rawValue,
         "flashAttn": flashAttn.rawValue, "retriedF16": retriedF16, "measuredResidentMB": measuredResidentMB,
         "vocabSize": vocabSize]
    }
}

/// Load-time parameters: the persisted `ContextInitParams` (A05) plus process-level knobs.
/// R3-23: prefill is chunked at n_ubatch (<= 128 for large vocabularies) so cancel latency is bounded by one chunk.
struct LlamaLoadOptions: Sendable {
    var params = ContextInitParams()
    /// Sampling in force until a turn passes its own (`completionInit(sampling:)`).
    var sampling = SamplingParams.voiceDefault
    /// nil = random seed each turn; a value makes sampling reproducible (tests). `sampling.seed >= 0` wins.
    var seed: UInt32? = nil
    var vocabOnly = false
    /// Bytes to leave free for what loads beside the model (the vision projector) when the context size is computed.
    var reserveBytes: UInt64 = 0
    /// The catalog's measured load growth for this model (anchors the memory estimate), if it has one.
    var anchorMB: Double?
    /// What C01 proved for the model (4.4): which mechanism gives a background build its cells, and how the build moves to sequence 0.
    var buildMechanism: BuildMechanism?
    var swapWay: SwapWay = .seqCopy
    #if DEBUG
    /// Test hook: skip `ContextInitParams.normalized()` so an illegal KV/FA combination reaches llama.cpp.
    var skipNormalize = false
    #endif

    var contextSize: UInt32 {
        get { UInt32(params.nCtx) }
        set { params.nCtx = Int(newValue) }
    }
    var nBatch: UInt32 {
        get { UInt32(params.nBatch) }
        set { params.nBatch = Int(newValue) }
    }
    /// nil = automatic (`ContextInitParams.defaultNUBatch`).
    var nUBatch: UInt32? {
        get { params.nUBatch.map { UInt32($0) } }
        set { params.nUBatch = newValue.map { Int($0) } }
    }
}

// MARK: - LlamaContext Actor

/// Work the model has done, as a counter: one tick per prefill chunk, per generated token and per background step. A wait that must tell a
/// long read from a stall (the harness's `timeline_turn` and `bg_wait`) compares it between looks.
enum WorkProgress {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var ticks: UInt64 = 0
    static func tick() { lock.lock(); ticks &+= 1; lock.unlock() }
    static var value: UInt64 { lock.lock(); defer { lock.unlock() }; return ticks }
}

/// A read that failed on a backend in error state is recovered and goes again once; any other failure, or a second one, is thrown.
enum RecoveredRead {
    static func run<T>(read: () async throws -> T, failedBackend: () -> Bool, recover: () async -> Bool) async throws -> T {
        do { return try await read() } catch LlamaContextError.decodeFailed where failedBackend() {
            guard await recover() else { throw LlamaContextError.decodeFailed }
            return try await read()
        }
    }
}

/// Thread-safe actor wrapping the llama.cpp C API for on-device LLM inference.
/// Based on the official llama.cpp SwiftUI example (LibLlama.swift).
actor LlamaContext {
    var model: OpaquePointer
    var context: OpaquePointer?
    var vocab: OpaquePointer
    /// The same vocab for `tokenCountNow`: read-only after init and valid while this actor is alive.
    nonisolated(unsafe) private let tokenizerVocab: OpaquePointer
    private var sampling: UnsafeMutablePointer<llama_sampler>?
    /// V04d: the lazy tool-call grammar chain (grammar + greedy, no repetition penalties), armed per pass by `armToolGrammar`.
    private var grammarChain: UnsafeMutablePointer<llama_sampler>?
    /// Mirrors llama.cpp's own trigger test (the trigger token, or the generated text ending with the literal), so the
    /// context knows when the grammar chain, not the main chain, must pick the next token.
    private var grammarTriggered = false
    private var triggerToken: llama_token?
    private var triggerBytes: [UInt8] = []
    private var triggerBuffer: [UInt8] = []
    /// Control tokens that must show as text while tool calls are on offer (a call's `<|tool_call_start|>`).
    private var specialRender: Set<llama_token> = []
    /// The next token is this one, not a sample: a first-position decision was "the call opener", and a sampled first token
    /// (temperature, top-k) could differ from the model's top choice the decision was made on.
    private var forcedToken: llama_token?
    /// Parsed lazy grammars by spec, never fed a token: each pass arms a clone (parsing a grammar is the slow part).
    private var grammarTemplates: [ToolGrammarSpec: (sampler: UnsafeMutablePointer<llama_sampler>, token: llama_token?)] = [:]
    var batch: llama_batch
    let batchCapacity: Int
    let chunkSize: Int
    var nCur: Int32 = 0
    private var nDecode: Int32 = 0
    private var isDone: Bool = false
    /// A turn's generation is under way (its prompt is read and it is not finished): background jobs never touch the context then.
    var turnLive = false
    /// The context holds a side sequence (`n_seq_max` > 1): a turn clears only its own sequence (4.4).
    nonisolated let hasSideSequence: Bool
    /// Background work state (4.4): the build lane, the job stop flag, the cached target. See `LlamaContext+Jobs.swift`.
    var jobs = JobState()
    /// The job stop flag: set from any thread, checked between prefill chunks. It never touches the turn abort flag or `prefixValid`.
    nonisolated let jobStop = JobStop()
    private var maxTokens: Int = 512
    private var seed: UInt32?
    private var samplingParams: SamplingParams
    nonisolated let loadReport: ContextLoadReport

    /// Threads in force now (gen, batch); nil until the first override.
    private(set) var appliedThreads: (gen: Int, batch: Int)?

    /// Runs generation and batch decode on `n` threads (the speech yield cap); nil restores the load-time counts.
    func setThreadOverride(_ n: Int?) {
        guard let context else { return }
        let gen = n.map { max(1, $0) } ?? loadReport.nThreads
        let batch = n.map { max(1, $0) } ?? loadReport.nThreadsBatch
        guard gen > 0, batch > 0 else { return }
        let current = appliedThreads ?? (loadReport.nThreads, loadReport.nThreadsBatch)
        guard current.gen != gen || current.batch != batch else { return }
        llama_set_n_threads(context, Int32(gen), Int32(batch))
        appliedThreads = (gen, batch)
    }

    /// Incremented by every `completionInit`/`clear()`; `completionLoop(id:)` yields nothing for a stale id.
    private(set) var generationID: UInt64 = 0
    /// False after an abort/cancel: the KV cache holds a partial prompt/reply and must not be reused (R3-14).
    var prefixValid = true
    private(set) var lastReason: GenerationReason?

    nonisolated let cancelState = LlamaCancelState()
    nonisolated let contextSize: Int

    /// Tokens whose K/V (or recurrent state) is resident now: the last prompt plus the accepted reply tokens.
    var kvEntries: [KVEntry] = []
    /// KV cells beyond positions held by images (M-RoPE image tokens share positions): the window is
    /// `nCur + kvExtraCells` cells full.
    var kvExtraCells = 0
    /// A07: true when the architecture can drop a KV tail with `llama_memory_seq_rm`. Recurrent and hybrid
    /// models (qwen35, LFM2.5) cannot roll their state back, so they use checkpoints (the primary design).
    nonisolated let supportsPrefixReuse: Bool
    /// Whether a partial `seq_rm` is accepted here: false from the start where C01 found it refused (`systemTrimAccepted`), and from the
    /// first refusal on (a sliding-window cache). Such a model takes the system and rolling checkpoints exactly as the hybrid ones (4.4).
    nonisolated let trim = TrimState()
    nonisolated var trimsInPlace: Bool { supportsPrefixReuse && !trim.refused }
    nonisolated let isRecurrent: Bool
    /// System-only snapshot and the rolling clean-history snapshot (R3-7).
    var systemCheckpoint: StateCheckpoint?
    var rollingCheckpoint: StateCheckpoint?
    /// V05 frame checkpoints: the start of the last user turn (before its frames), and the turn up to its last frame.
    var turnCheckpoint: StateCheckpoint?
    var beforeLastFrameCheckpoint: StateCheckpoint?
    /// T03.1: the end of the last user message, taken when that message carries a recall block.
    var userEndCheckpoint: StateCheckpoint?
    /// Last prefill's prefix facts (harness/tests).
    private(set) var lastPrefix: PrefillStats?
    var snapshotCount = 0

    // Static ref-counted backend init/free — called once, not per instance
    private static var backendRefCount = 0
    private static let backendLock = NSLock()

    static func retainBackend() {
        backendLock.lock()
        defer { backendLock.unlock() }
        if backendRefCount == 0 {
            LlamaLog.install()
            llama_backend_init()
        }
        backendRefCount += 1
    }

    static func releaseBackend() {
        backendLock.lock()
        defer { backendLock.unlock() }
        backendRefCount -= 1
        if backendRefCount == 0 {
            llama_backend_free()
        }
    }

    /// `llama_model_size` captured at creation (weights bytes).
    nonisolated let modelSizeBytes: UInt64

    /// Create a new LlamaContext by loading a GGUF model file.
    static func create(path: String, contextSize: UInt32 = 0) throws -> LlamaContext {
        var o = LlamaLoadOptions()
        o.contextSize = contextSize
        return try create(path: path, options: o)
    }

    static func create(path: String, options: LlamaLoadOptions) throws -> LlamaContext {
        retainBackend()

        #if DEBUG
        var wanted = options.skipNormalize ? options.params : options.params.normalized()
        #else
        var wanted = options.params.normalized()
        #endif
        var modelParams = llama_model_default_params()
        #if targetEnvironment(simulator)
        modelParams.n_gpu_layers = 0
        #else
        modelParams.n_gpu_layers = Int32(wanted.nGpuLayers)   // 99 = every layer on the Metal GPU
        #endif
        modelParams.load_mode = wanted.useMmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE
        modelParams.vocab_only = options.vocabOnly

        guard let model = llama_model_load_from_file(path, modelParams) else {
            releaseBackend()
            throw LlamaContextError.modelLoadFailed
        }

        var report = ContextLoadReport()
        if options.vocabOnly {
            return LlamaContext(model: model, context: nil, options: options, report: report)
        }

        let vocabSize = Int(llama_vocab_n_tokens(llama_model_get_vocab(model)))
        report.vocabSize = vocabSize

        // The context size is decided here, once: the user's value for this model (at most the trained length), else the
        // automatic one: min(trained length, what fits in memory next to everything else that is resident).
        let trained = Int(llama_model_n_ctx_train(model))
        let geometry = ModelGeometry.read(path: path)
        let auto = wanted.nCtx > 0 ? 0 : ContextSizing.automatic(
            geometry: geometry, trained: trained, weightsBytes: UInt64(llama_model_size(model)), params: wanted, anchorMB: options.anchorMB,
            reserveBytes: options.reserveBytes)
        wanted.nCtx = ContextSizing.effective(userValue: wanted.nCtx, automatic: auto, trained: trained)
        // llama.cpp advises a full-size cache for a sliding-window model that holds two sequences (4.4); the estimator counts the larger cache.
        if wanted.nSeqMax > 1, llama_model_n_swa(model) > 0 { wanted.swaFull = true }
        logger.info("[llm.local] n_ctx=\(wanted.nCtx) automatic=\(auto) trained=\(trained) reserve_mb=\(MemoryBudget.mb(options.reserveBytes))")

        func ggml(_ t: KVCacheType) -> ggml_type {
            switch t {
            case .f16: return GGML_TYPE_F16
            case .q8_0: return GGML_TYPE_Q8_0
            case .q4_0: return GGML_TYPE_Q4_0
            }
        }

        /// One `llama_init_from_model` attempt; also records the resident-footprint growth.
        func attempt(_ p: ContextInitParams) -> (OpaquePointer?, ContextLoadReport) {
            var r = report
            var c = llama_context_default_params()
            let ub = p.resolvedNUBatch(vocabSize: vocabSize)
            let threads = p.resolvedThreads()
            c.n_ctx = UInt32(p.nCtx)
            c.n_batch = UInt32(p.nBatch)
            c.n_ubatch = UInt32(ub)
            c.n_threads = Int32(threads.gen)
            c.n_threads_batch = Int32(threads.batch)
            c.type_k = ggml(p.cacheTypeK)
            c.type_v = ggml(p.cacheTypeV)
            c.n_seq_max = UInt32(p.nSeqMax)
            c.kv_unified = p.kvUnified
            if let full = p.swaFull { c.swa_full = full }
            switch p.flashAttn {
            case .auto: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
            case .enabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            case .disabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
            }
            let before = MemoryBudget.footprint()
            let ctx = llama_init_from_model(model, c)
            let after = MemoryBudget.footprint()
            r.nCtx = p.nCtx; r.nBatch = p.nBatch; r.nUBatch = ub
            r.nThreads = threads.gen; r.nThreadsBatch = threads.batch; r.nGpuLayers = p.nGpuLayers
            r.cacheTypeK = p.cacheTypeK; r.cacheTypeV = p.cacheTypeV; r.flashAttn = p.flashAttn
            r.measuredResidentMB = after > before ? MemoryBudget.mb(after - before) : 0
            return (ctx, r)
        }

        var (context, used) = attempt(wanted)
        if context == nil, wanted.cacheTypeK.isQuantized || wanted.cacheTypeV.isQuantized || wanted.flashAttn != .auto {
            // R2: a KV-type/flash-attention failure is not a bad-model verdict: retry ONCE with f16 + auto.
            logger.warning("[llm.local] ctx retry f16 (k=\(wanted.cacheTypeK.rawValue) v=\(wanted.cacheTypeV.rawValue) fa=\(wanted.flashAttn.rawValue) failed)")
            (context, used) = attempt(wanted.withF16KV())
            used.retriedF16 = true
        }
        guard let context else {
            llama_model_free(model)
            releaseBackend()
            throw LlamaContextError.contextCreationFailed
        }
        report = used
        if modelParams.n_gpu_layers > 0 { MetalRuntime.markWarm() }
        ResidentMeasurements.shared.record(
            ResidentMeasurements.key(model: path, nCtx: used.nCtx, nUBatch: used.nUBatch, kvK: used.cacheTypeK,
                                     kvV: used.cacheTypeV, fa: used.flashAttn == .enabled),
            mb: used.measuredResidentMB)
        logger.info("[llm.local] ctx n_ctx=\(used.nCtx) n_batch=\(used.nBatch) n_ubatch=\(used.nUBatch) threads=\(used.nThreads)/\(used.nThreadsBatch) kv=\(used.cacheTypeK.rawValue)/\(used.cacheTypeV.rawValue) fa=\(used.flashAttn.rawValue) mmap=\(wanted.useMmap) gpu_layers=\(used.nGpuLayers) vocab=\(vocabSize) measuredResidentMB=\(used.measuredResidentMB)")

        return LlamaContext(model: model, context: context, options: options, report: report)
    }

    /// Contexts (with weights) currently alive in the process. A07: a model swap must never see 2 (memory).
    private static var liveCount = 0
    private static let liveLock = NSLock()
    static var liveContexts: Int { liveLock.withLock { liveCount } }
    /// Highest `liveContexts` ever observed since launch (test/harness evidence for "never two resident").
    private(set) static var peakLiveContexts = 0
    /// Restarts the peak at the current live count (tests measuring one window).
    static func resetPeakLiveContexts() { liveLock.withLock { peakLiveContexts = liveCount } }

    private init(model: OpaquePointer, context: OpaquePointer?, options: LlamaLoadOptions, report: ContextLoadReport) {
        if context != nil {
            Self.liveLock.withLock { Self.liveCount += 1; Self.peakLiveContexts = max(Self.peakLiveContexts, Self.liveCount) }
        }
        self.modelSizeBytes = UInt64(llama_model_size(model))
        let recurrent = llama_model_is_recurrent(model) || llama_model_is_hybrid(model)
        self.isRecurrent = recurrent
        self.supportsPrefixReuse = !recurrent
        self.hasSideSequence = options.params.nSeqMax > 1
        self.jobs.mechanism = options.buildMechanism
        self.jobs.swapWay = options.swapWay
        self.model = model
        self.context = context
        let nBatch = report.nBatch > 0 ? report.nBatch : options.params.nBatch
        let nUBatch = report.nUBatch > 0 ? report.nUBatch : nBatch
        self.batchCapacity = nBatch
        self.chunkSize = max(1, min(nUBatch, nBatch))
        self.contextSize = report.nCtx > 0 ? report.nCtx : options.params.nCtx
        self.seed = options.seed
        self.samplingParams = options.sampling.clamped()
        self.loadReport = report
        self.batch = llama_batch_init(Int32(nBatch), 0, 1)
        self.vocab = llama_model_get_vocab(model)
        self.tokenizerVocab = llama_model_get_vocab(model)
        if let context {
            // Cooperative abort on the CPU path; the between-chunk checks are the guaranteed mechanism.
            llama_set_abort_callback(context, { data in
                guard let data else { return false }
                return Unmanaged<LlamaCancelState>.fromOpaque(data).takeUnretainedValue().isAborted
            }, Unmanaged.passUnretained(cancelState).toOpaque())
            self.sampling = Self.makeSampler(vocab: vocab, params: samplingParams, seed: seed)
        }
    }

    /// Builds the sampler chain for `params` (see `SamplingParams.chainStages`). The old fixed
    /// presence-penalty-2.0 chain is gone: every value comes from `params`.
    static func makeSampler(vocab: OpaquePointer, params raw: SamplingParams, seed: UInt32?, ban: llama_token? = nil) -> UnsafeMutablePointer<llama_sampler> {
        let p = raw.clamped()
        let s = p.fixedSeed ?? seed ?? UInt32(LLAMA_DEFAULT_SEED)
        let nVocab = llama_vocab_n_tokens(vocab)
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        if let ban {   // a pass that must not call a tool: the call opener can never be chosen
            var bias = llama_logit_bias(token: ban, bias: -Float.infinity)
            llama_sampler_chain_add(chain, llama_sampler_init_logit_bias(nVocab, 1, &bias))
        }
        llama_sampler_chain_add(chain, llama_sampler_init_penalties(nVocab, Int32(p.penaltyLastN), Float(p.penaltyRepeat), Float(p.penaltyFreq), Float(p.penaltyPresent)))
        if p.mirostat == 0 {
            if p.topK > 0 { llama_sampler_chain_add(chain, llama_sampler_init_top_k(Int32(p.topK))) }
            if p.typicalP < 1 { llama_sampler_chain_add(chain, llama_sampler_init_typical(Float(p.typicalP), 1)) }
            if p.topP < 1 { llama_sampler_chain_add(chain, llama_sampler_init_top_p(Float(p.topP), 1)) }
            if p.minP > 0 { llama_sampler_chain_add(chain, llama_sampler_init_min_p(Float(p.minP), 1)) }
        }
        llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(p.temperature)))
        switch p.mirostat {
        case 1: llama_sampler_chain_add(chain, llama_sampler_init_mirostat(nVocab, s, Float(p.tau), Float(p.eta), 100))
        case 2: llama_sampler_chain_add(chain, llama_sampler_init_mirostat_v2(s, Float(p.tau), Float(p.eta)))
        default:
            llama_sampler_chain_add(chain, p.temperature <= 0 ? llama_sampler_init_greedy() : llama_sampler_init_dist(s))
        }
        return chain
    }

    /// Names llama.cpp reports for the chain `makeSampler` builds for `params` (tests, evidence).
    func samplerChainNames(for params: SamplingParams) -> [String] {
        let chain = Self.makeSampler(vocab: vocab, params: params, seed: seed)
        defer { llama_sampler_free(chain) }
        return (0..<Int(llama_sampler_chain_n(chain))).map { i in
            llama_sampler_chain_get(chain, Int32(i)).flatMap { llama_sampler_name($0) }.map { String(cString: $0) } ?? "?"
        }
    }

    /// Sampling used by turns that do not pass their own.
    var currentSampling: SamplingParams { samplingParams }

    func setSampling(_ params: SamplingParams) {
        samplingParams = params.clamped()
    }

    deinit {
        if context != nil { Self.liveLock.withLock { Self.liveCount -= 1 } }
        if let sampling { llama_sampler_free(sampling) }
        if let grammarChain { llama_sampler_free(grammarChain) }
        for t in grammarTemplates.values { llama_sampler_free(t.sampler) }
        vision?.free()   // before the model: the projector context points at it
        if let s = jobs.note?.sampler { llama_sampler_free(s) }
        Self.freeJobContext(jobs.second)
        llama_batch_free(batch)
        if let context {
            llama_set_abort_callback(context, nil, nil)
            llama_free(context)
        }
        llama_model_free(model)
        LlamaContext.releaseBackend()
    }

    // MARK: Model metadata (A04b)

    /// Raw facts read from a model loaded with `vocab_only` (no weights, no context).
    struct RawModelMeta {
        var name: String?
        var nParams: UInt64
        var nCtxTrain: Int
        var chatTemplate: String?
        var bosToken: String?
        var eosToken: String?
        var meta: [String: String]
    }

    /// Reads metadata through llama.cpp with a `vocab_only` load. Callers MUST have run `GGUFValidator` first
    /// and wrap this in `ModelSentinel.guarded` (untrusted file).
    static func readModelMeta(path: String, extraKeys: [String]) throws -> RawModelMeta {
        retainBackend()
        defer { releaseBackend() }
        var p = llama_model_default_params()
        p.vocab_only = true
        p.n_gpu_layers = 0
        guard let model = llama_model_load_from_file(path, p) else { throw GGUFError.llamaRejected }
        defer { llama_model_free(model) }
        func metaString(_ key: String) -> String? {
            var buf = [CChar](repeating: 0, count: 256)
            var n = llama_model_meta_val_str(model, key, &buf, buf.count)
            if n < 0 { return nil }
            if Int(n) >= buf.count {
                buf = [CChar](repeating: 0, count: Int(n) + 1)
                n = llama_model_meta_val_str(model, key, &buf, buf.count)
                if n < 0 { return nil }
            }
            return String(cString: buf)
        }
        let vocab = llama_model_get_vocab(model)
        func tokenText(_ t: llama_token) -> String? {
            guard t >= 0, let c = llama_vocab_get_text(vocab, t) else { return nil }
            return String(cString: c)
        }
        var meta: [String: String] = [:]
        for k in extraKeys { if let v = metaString(k) { meta[k] = v } }
        let template = llama_model_chat_template(model, nil).map { String(cString: $0) }
        // A vocabulary that does not add a BOS (Qwen: llama.cpp still reports an id) has no BOS for templates.
        let bos = llama_vocab_get_add_bos(vocab) ? tokenText(llama_vocab_bos(vocab)) : nil
        return RawModelMeta(name: metaString("general.name"), nParams: llama_model_n_params(model),
                            nCtxTrain: Int(llama_model_n_ctx_train(model)), chatTemplate: template,
                            bosToken: bos, eosToken: tokenText(llama_vocab_eos(vocab)), meta: meta)
    }

    // MARK: Tokenization

    /// `tokenCount` without waiting for the actor: tokenizing only reads the vocab, so a persona save or editor count
    /// is answered at once even while a prefill/decode (synchronous inside the actor) is running.
    nonisolated func tokenCountNow(_ text: String) -> Int {
        Self.tokenize(tokenizerVocab, text, addSpecial: false).count
    }

    /// Number of tokens `text` encodes to (special tokens parsed, no BOS), 0 for empty text.
    func tokenCount(_ text: String) -> Int {
        Self.tokenize(vocab, text, addSpecial: false).count
    }

    /// Tokens the prompt `text` really takes in the context: tokenised exactly as `completionInit` reads it (BOS where the template adds one).
    func promptTokenCount(_ text: String, addSpecial: Bool) -> Int {
        Self.tokenize(vocab, text, addSpecial: addSpecial).count
    }

    static func tokenize(_ vocab: OpaquePointer, _ text: String, addSpecial: Bool) -> [llama_token] {
        let utf8 = text.utf8CString
        let len = Int32(utf8.count - 1)
        guard len > 0 else { return [] }
        // First call with nil buffer returns negative required count
        let required = utf8.withUnsafeBufferPointer { buffer in
            llama_tokenize(vocab, buffer.baseAddress, len, nil, 0, addSpecial, true)
        }
        let n = abs(required)
        guard n > 0 else { return [] }
        var tokens = [llama_token](repeating: llama_token(), count: Int(n))
        let actual = utf8.withUnsafeBufferPointer { buffer in
            llama_tokenize(vocab, buffer.baseAddress, len, &tokens, n, addSpecial, true)
        }
        return Array(tokens.prefix(max(0, Int(actual))))
    }

    /// Fits a ChatML-style prompt into `n_ctx - reserve` (see `PromptFitter`), using the loaded tokenizer. `reserve` is what the
    /// turn keeps free: the reply, the thinking allowance, the continuation prefix and the measured tool block.
    func fitPrompt(_ input: PromptFitter.Input, reserve: Int) -> PromptFitter.Output {
        let budget = max(8, contextSize - reserve)
        return PromptFitter.fit(input, budget: budget) { [vocab] in Self.tokenize(vocab, $0, addSpecial: false).count }
    }

    // MARK: Generation

    /// Tokenize and evaluate the prompt in chunks of `n_ubatch`, preparing for token generation.
    /// Cancel is honoured between every chunk. Returns stats; `cancelled` is true when aborted.
    /// The returned `id` must be passed to `completionLoop(id:)`.
    @discardableResult
    func completionInit(text: String, maxTokens: Int = 512, addSpecial: Bool = true, sampling newSampling: SamplingParams? = nil,
                        reuse: Bool = false, hints: PrefixHints = PrefixHints(), images: [VisionImage] = [],
                        stub: String? = nil, opener: String? = nil, banOpener: String? = nil) throws -> PrefillStats {
        guard let context else { throw LlamaContextError.contextCreationFailed }
        if jobs.note?.inLiveSequence == true { dropNote(keepProgress: false) }   // a note job reading behind the live prompt gives its cells back first
        turnLive = false
        storedDecision = nil
        stubPrefilled = false
        forcedToken = nil
        openerTokens = opener.flatMap { Self.tokenize(vocab, $0, addSpecial: false).first }.map { [$0] } ?? []
        generationID &+= 1
        let id = generationID
        cancelState.rearm()
        isDone = false
        lastReason = nil
        nCur = 0
        nDecode = 0
        self.maxTokens = max(1, maxTokens)

        // New turn: a freshly seeded sampler (random unless a fixed seed is configured).
        let kvWasValid = prefixValid
        let liveKV = kvEntries
        kvEntries = []
        kvExtraCells = 0
        if let newSampling { samplingParams = newSampling.clamped() }
        if let sampling { llama_sampler_free(sampling) }
        disarmToolGrammar()   // the grammar is armed per pass, after the prompt is in
        sampling = Self.makeSampler(vocab: vocab, params: samplingParams, seed: seed, ban: banOpener.flatMap { o in let k = Self.tokenize(vocab, o, addSpecial: false); return k.count == 1 ? k[0] : nil })   // only an opener that is one token: banning the first token of a longer one (`[`) would block ordinary text
        logger.info("[sampler] chain=\(samplingParams.chainDescription) temp=\(samplingParams.temperature) seed=\(samplingParams.seed) mirostat=\(samplingParams.mirostat)")

        // The prompt as entries: text tokens, and (V02) whole image chunks split out by `mtmd_tokenize`.
        // `addSpecial` is false when the rendered template already starts with its BOS (no double BOS).
        var promptChunks: PromptChunks?
        var entries: [KVEntry]
        if images.isEmpty {
            entries = KVEntries.text(Self.tokenize(vocab, text, addSpecial: addSpecial))
        } else {
            guard let vision, vision.isLoaded else {
                logger.error("[vision] prompt has \(images.count) image(s) but no projector is loaded")
                resetMemory(context)
                throw LlamaContextError.decodeFailed
            }
            do {
                let pc = try vision.tokenize(text: text, addSpecial: addSpecial, images: images)
                promptChunks = pc
                entries = pc.entries
            } catch {
                resetMemory(context)
                throw LlamaContextError.decodeFailed
            }
        }
        guard !entries.isEmpty, !(entries.last?.isImage ?? false) else {
            resetMemory(context)
            throw LlamaContextError.decodeFailed
        }
        // The first-position stub (V04d) rides in the same prefill: the model's top choice is read at the last prompt token, before it.
        var stubTokens: [llama_token] = []
        if let stub, !stub.isEmpty { stubTokens = Self.tokenize(vocab, stub, addSpecial: false); entries += KVEntries.text(stubTokens) }
        let promptCount = entries.count - stubTokens.count
        stubPrefilled = !stubTokens.isEmpty
        let nCtx = Int(llama_n_ctx(context))
        let total = KVEntries.cells(entries)         // KV cells the prompt occupies
        let totalPositions = KVEntries.positions(entries)
        guard total < nCtx else {
            resetMemory(context)
            throw LlamaContextError.promptTooLong
        }
        // A turn that arrives with no room beside the build in the shared cells takes them: the build yields (4.4), nothing waits.
        if hasSideSequence, sideInUse, total + sideCells >= nCtx { discardJobs() }
        // Never let the reply overrun the window.
        let room = nCtx - total
        if room < self.maxTokens {
            logger.warning("[llm.prefill] reply_clamped requested=\(self.maxTokens) room=\(room) prompt_tokens=\(total) n_ctx=\(nCtx)")
        }
        self.maxTokens = min(self.maxTokens, room)
        let imageCells = total - entries.reduce(0) { $0 + ($1.isImage ? 0 : 1) }
        if imageCells > 0 { logger.info("[vision] prompt tokens=\(total - imageCells)+\(imageCells) positions=\(totalPositions) images=\(images.count)") }

        // Positions at each entry start (text-only prompts: position == entry index).
        var startPos = [Int](repeating: 0, count: entries.count + 1)
        for i in 0..<entries.count { startPos[i + 1] = startPos[i] + entries[i].positions }

        // Choose how much of the prompt's state already exists (A07). Order: live KV prefix (`seq_rm`, only
        // where the architecture allows it), then the longest matching snapshot, else a full prefill. All
        // comparisons are over entries, so an image reuses its state only when it is the same image.
        var mode = PrefixMode.full
        var reusedEntries = 0
        if reuse {
            if trimsInPlace, kvWasValid, !liveKV.isEmpty, let mem = llama_get_memory(context) {
                let n = KVEntries.commonPrefix(liveKV, entries, limit: promptCount - 1)
                if n > 0 {
                    var refused = false
                    var refusedByFault = false
                    #if DEBUG
                    refused = faults.contains(.seqRmFails)   // test hook: SWA-style seq_rm refusal
                    refusedByFault = refused
                    #endif
                    if !refused, llama_memory_seq_rm(mem, 0, Int32(startPos[n]), -1) {
                        mode = .seqRm; reusedEntries = n
                    } else {
                        logger.warning("[llm.prefix] seq_rm refused at pos=\(startPos[n]): falling back")
                        if !refusedByFault { trim.refuse() }
                    }
                }
            }
            if mode == .full {
                for ck in [rollingCheckpoint, beforeLastFrameCheckpoint, turnCheckpoint, userEndCheckpoint, systemCheckpoint].compactMap({ $0 }).sorted(by: { $0.tokens > $1.tokens }) where ck.tokens < promptCount && ck.tokens > 0 {
                    guard KVEntries.hash(entries, count: ck.tokens) == ck.hash, startPos[ck.tokens] == ck.positions || ck.positions == 0 else {
                        logger.warning("[llm.prefix] checkpoint hash mismatch tokens=\(ck.tokens): skipped")
                        continue
                    }
                    resetMemory(context)
                    var wrote = ck.data.withUnsafeBufferPointer { llama_state_seq_set_data(context, $0.baseAddress, $0.count, 0) }
                    #if DEBUG
                    if faults.contains(.setDataFails) { wrote = 0 }   // test hook: llama_state_seq_set_data returned 0
                    #endif
                    let ok = wrote > 0
                    if ok { mode = .checkpoint; reusedEntries = ck.tokens; break }
                    logger.warning("[llm.prefix] checkpoint restore failed tokens=\(ck.tokens): full re-prefill")
                }
            }
        }
        if mode == .full { resetMemory(context) }
        prefixValid = true
        let reused = KVEntries.cells(entries, count: reusedEntries)   // cells whose state was reused

        // Boundaries (entry indices, always chunk boundaries) to snapshot while prefilling (recurrent models
        // only: elsewhere `seq_rm` serves). Each hint is re-split into entries and must be a prefix of the prompt.
        // The boundaries also split the prefill when `reuse` is off, so the chunks (and with them the numbers the GPU computes) are the same
        // with and without reuse; only the snapshot itself needs `reuse`.
        var marks: [(entry: Int, kind: CheckpointKind)] = []
        if !trimsInPlace {
            func boundary(_ t: String?) -> Int? {
                guard let t, !t.isEmpty else { return nil }
                let p: [KVEntry]
                let k = MediaMarker.count(in: t)
                if k == 0 {
                    p = KVEntries.text(Self.tokenize(vocab, t, addSpecial: addSpecial))
                } else {
                    guard k <= images.count, let vision, let pc = try? vision.tokenize(text: t, addSpecial: addSpecial, images: Array(images[0..<k])) else { return nil }
                    p = pc.entries
                }
                guard !p.isEmpty, p.count < promptCount, Array(entries[0..<p.count]) == p, !(p.last?.isImage ?? false) else { return nil }
                return p.count
            }
            let sys = boundary(hints.systemText)
            let hist = boundary(hints.historyText)
            let turn = boundary(hints.turnText), preLast = boundary(hints.beforeLastFrameText), userEnd = boundary(hints.userEndText)
            if let sys, sys > reusedEntries { marks.append((sys, .system)) }
            if let turn, turn > reusedEntries, turn != sys { marks.append((turn, .turn)) }
            if let preLast, preLast > reusedEntries, preLast != sys, preLast != turn { marks.append((preLast, .beforeLastFrame)) }
            if let hist, hist > reusedEntries, hist != sys, hist != preLast { marks.append((hist, .rolling)) }
            if let userEnd, userEnd > reusedEntries, ![sys, turn, preLast, hist].contains(userEnd) { marks.append((userEnd, .userEnd)) }
            marks.sort { $0.entry < $1.entry }
        }

        let started = DispatchTime.now().uptimeNanoseconds
        var maxChunkMs = 0.0
        var chunkMs: [Double] = []
        chunkMs.reserveCapacity(total / max(1, chunkSize) + 8)
        var chunks = 0
        var e = reusedEntries
        var nPast = startPos[e]
        func stats(cancelled: Bool) -> PrefillStats {
            var st = finishPrefill(id: id, total: total, chunks: chunks, started: started, maxChunkMs: maxChunkMs, chunkMs: chunkMs, cancelled: cancelled, mode: mode, reused: reused)
            st.reused = reused
            st.imageTokens = imageCells
            lastPrefix = st
            return st
        }
        while e < entries.count {
            if cancelState.isAborted || Task.isCancelled || id != generationID {
                return stats(cancelled: true)
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            var rc: Int32
            if case .image(let imageID, _, _) = entries[e] {
                guard let vision, let chunk = promptChunks?.imageChunks[e] else { throw LlamaContextError.decodeFailed }
                guard cancelState.enterDecode() else { return stats(cancelled: true) }
                do {
                    // Cached embeddings when this image was encoded ahead (V05) or earlier; encoded now otherwise.
                    let r = try vision.decodeImage(chunk: chunk, id: imageID, lctx: context, nPast: nPast, nBatch: chunkSize)
                    rc = r.rc
                    nPast = r.rc == 0 ? r.newNPast : nPast
                } catch {
                    cancelState.exitDecode()
                    prefixValid = false
                    logger.error("[vision] image decode failed: \(error.localizedDescription)")
                    throw LlamaContextError.decodeFailed
                }
                cancelState.exitDecode()
                e += 1
            } else {
                var end = e
                let limit = min(entries.count, e + chunkSize)
                let markEnd = marks.first(where: { $0.entry > e })?.entry ?? Int.max
                while end < limit, end < markEnd, !entries[end].isImage { end += 1 }
                llama_batch_clear(&batch)
                for i in e..<end {
                    guard case .text(let tok) = entries[i] else { continue }
                    let ok = llama_batch_add(&batch, capacity: batchCapacity, tok, Int32(nPast), [0], i == entries.count - 1 || (!stubTokens.isEmpty && i == promptCount - 1))
                    precondition(ok, "chunk exceeds batch capacity")  // chunkSize <= n_batch by construction
                    nPast += 1
                }
                guard cancelState.enterDecode() else { return stats(cancelled: true) }
                rc = llama_decode(context, batch)
                if rc == 1, hasSideSequence, sideInUse { discardJobs(); rc = llama_decode(context, batch) }   // no slot beside the build: it yields its cells
                cancelState.exitDecode()
                if rc == 0, !stubTokens.isEmpty, promptCount - 1 >= e, promptCount - 1 < end, let logits = llama_get_logits_ith(context, Int32(promptCount - 1 - e)) {
                    storedDecision = argmax(logits)
                }
                e = end
            }
            let thisChunkMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            maxChunkMs = max(maxChunkMs, thisChunkMs)
            chunkMs.append(thisChunkMs)
            WorkProgress.tick()
            chunks += 1
            if rc == 2 || (rc != 0 && cancelState.isAborted) {
                return stats(cancelled: true)
            }
            if rc == 1 {   // no slot even with the build gone (or none beside nothing: the window is full): the prompt does not fit the shared buffer
                prefixValid = false
                throw LlamaContextError.promptTooLong
            }
            guard rc >= 0 else {
                prefixValid = false
                cancelState.markFailed()
                logger.error("[llm.prefill] decode_failed rc=\(rc) chunk=\(chunks) tokens=\(total) footprint_mb=\(MemoryBudget.mb(MemoryBudget.footprint())) available_mb=\(MemoryBudget.mb(MemoryBudget.available()))")
                throw LlamaContextError.decodeFailed
            }
            if reuse, let m = marks.first(where: { $0.entry == e }) { snapshot(context, entries: entries, count: e, positions: nPast, kind: m.kind) }
        }

        nCur = Int32(nPast)
        if let sampling { for t in stubTokens { llama_sampler_accept(sampling, t) } }
        kvEntries = entries
        kvExtraCells = KVEntries.extraCells(entries)
        turnLive = true
        return stats(cancelled: false)
    }

    /// Prompt tokens each image takes (image tokens plus the begin/end tokens around it), by image id, for
    /// fitting. Falls back to the `image_max_tokens` cap when an image cannot be measured.
    /// What an image costs when it cannot be measured (no projector, or the measure failed): the projector's own `image_max_tokens`
    /// cap (`VisionContext.imageMaxTokens`) plus the begin and end tokens around it. The one source of that number: every place that prices an image without
    /// a measurement uses this.
    static let imageFallbackTokens = VisionContext.imageMaxTokens + 2

    func imageCosts(_ images: [VisionImage]) -> [UUID: Int] {
        var out: [UUID: Int] = [:]
        for img in images where out[img.id] == nil {
            out[img.id] = ((try? vision?.measure(img))?.tokens ?? VisionContext.imageMaxTokens) + 2
        }
        return out
    }

    // MARK: Vision (V02)

    /// The projector attached to this context (nil = text only).
    private(set) var vision: VisionContext?

    /// Loads the projector for this model and attaches it. Frees any projector already attached.
    func attachVision(mmprojPath: String) throws -> VisionContext {
        freeVision()
        let v = try VisionContext.load(mmprojPath: mmprojPath, model: model, nThreads: loadReport.nThreadsBatch > 0 ? loadReport.nThreadsBatch : loadReport.nThreads)
        do { try v.checkUBatch(loadReport.nUBatch > 0 ? loadReport.nUBatch : chunkSize) } catch { v.free(); throw error }
        v.owner = self
        vision = v
        return v
    }

    /// Frees the projector. Must run before the model is freed (the provider calls this before dropping the context).
    func freeVision() {
        vision?.free()
        vision = nil
    }

    /// Clears the whole KV/recurrent memory (sequence 0) and forgets which tokens were resident.
    private func resetMemory(_ context: OpaquePointer) {
        if let memory = llama_get_memory(context) {
            // A turn clears only its own sequence: the build in the side sequence stays (4.4).
            if hasSideSequence { _ = llama_memory_seq_rm(memory, 0, -1, -1) } else { llama_memory_clear(memory, false) }
        }
        kvEntries = []; kvExtraCells = 0
    }

    /// Copies sequence 0's state after `count` prompt entries / `positions` positions (the KV holds exactly
    /// `entries[0..<count]` now).
    private func snapshot(_ context: OpaquePointer, entries: [KVEntry], count pos: Int, positions: Int, kind: CheckpointKind) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let size = llama_state_seq_get_size(context, 0)
        guard size > 0 else { return }
        var data = [UInt8](repeating: 0, count: size)
        let wrote = data.withUnsafeMutableBufferPointer { llama_state_seq_get_data(context, $0.baseAddress, $0.count, 0) }
        guard wrote == size else {
            logger.warning("[llm.prefix] snapshot failed wrote=\(wrote) size=\(size)")
            return
        }
        let copyMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        let ck = StateCheckpoint(tokens: pos, hash: KVEntries.hash(entries, count: pos), data: data, positions: positions, copyMs: copyMs)
        switch kind {
        case .system: systemCheckpoint = ck
        case .rolling: rollingCheckpoint = ck
        case .turn: turnCheckpoint = ck
        case .beforeLastFrame: beforeLastFrameCheckpoint = ck
        case .userEnd: userEndCheckpoint = ck
        }
        snapshotCount += 1
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        logger.info("[llm.prefix] snapshot kind=\(kind.rawValue) tokens=\(pos) mb=\(String(format: "%.1f", ck.megabytes)) ms=\(String(format: "%.1f", ms))")
    }

    /// C01: the checkpoints the context holds now, each with its size, the time its copy out took when it was snapshotted, and the time
    /// to restore it into the context (measured here, with the context's own restore call). The live state is gone afterwards.
    func checkpointCosts() -> [[String: Any]] {
        guard let context else { return [] }
        var rows: [[String: Any]] = []
        let all: [(CheckpointKind, StateCheckpoint?)] = [(.system, systemCheckpoint), (.rolling, rollingCheckpoint), (.turn, turnCheckpoint), (.beforeLastFrame, beforeLastFrameCheckpoint)]
        for (kind, ck) in all {
            guard let ck else { continue }
            resetMemory(context)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let wrote = ck.data.withUnsafeBufferPointer { llama_state_seq_set_data(context, $0.baseAddress, $0.count, 0) }
            let restore = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            rows.append(["kind": kind.rawValue, "tokens": ck.tokens, "mb": (ck.megabytes * 10).rounded() / 10, "copyMs": (ck.copyMs * 10).rounded() / 10,
                         "restoreMs": wrote > 0 ? (restore * 10).rounded() / 10 : NSNull()])
        }
        resetMemory(context)
        prefixValid = false
        return rows
    }

    /// Total bytes held by the snapshots (counts toward phys_footprint and D05).
    var checkpointBytes: Int {
        [systemCheckpoint, rollingCheckpoint, turnCheckpoint, beforeLastFrameCheckpoint, userEndCheckpoint, jobs.build.system, jobs.build.rolling].reduce(0) { $0 + ($1?.data.count ?? 0) }
            + Int(jobs.secondMB * 1_048_576)   // a build context's memory counts like a checkpoint's (the fit check, 4.4)
    }

    #if DEBUG
    /// Test hooks (A07 failure paths): force the three restore/reuse failures without a corrupt model.
    struct PrefixFaults: OptionSet {
        let rawValue: Int
        static let setDataFails = PrefixFaults(rawValue: 1)   // llama_state_seq_set_data returns 0
        static let seqRmFails = PrefixFaults(rawValue: 2)     // llama_memory_seq_rm refuses (SWA)
    }
    var faults: PrefixFaults = []
    func setFaults(_ f: PrefixFaults) { faults = f }
    /// Flips one bit of every checkpoint's hash, as if the stored prefix no longer matched the prompt.
    func tamperCheckpointHashes() {
        if let c = systemCheckpoint { systemCheckpoint = StateCheckpoint(tokens: c.tokens, hash: c.hash ^ 1, data: c.data, positions: c.positions) }
        if let c = rollingCheckpoint { rollingCheckpoint = StateCheckpoint(tokens: c.tokens, hash: c.hash ^ 1, data: c.data, positions: c.positions) }
    }
    #endif

    /// What a memory warning decides from: the checkpoints held and the reading speed of the last completed prefill (tokens read, not reused, per second; 0 before any).
    func checkpointSummary() -> (checkpoints: [WarningShedding.Checkpoint], readTokensPerSecond: Double) {
        // Every snapshot `checkpointBytes` counts (the settled extra is recorded net of them), so the design point the warning measures against holds the same bytes.
        let all: [(CheckpointKind, StateCheckpoint?)] = [(.system, systemCheckpoint), (.rolling, rollingCheckpoint), (.turn, turnCheckpoint), (.beforeLastFrame, beforeLastFrameCheckpoint), (.userEnd, userEndCheckpoint)]
        let held = all.compactMap { k, c in c.map { WarningShedding.Checkpoint(kind: k, tokens: $0.tokens, bytes: UInt64($0.data.count)) } }
        let done = lastPrefix.flatMap { $0.cancelled ? nil : $0 }
        let read = done.map { $0.tokens - $0.reused } ?? 0
        let ms = done?.ms ?? 0
        return (held, read > 0 && ms > 0 ? Double(read) / (ms / 1000) : 0)
    }

    /// Frees the llama context (KV and compute buffers) of a context whose backend failed, so a rebuild does not hold two of them at once. The
    /// weights are freed with the object.
    func releaseDeadContext() {
        discardJobs()
        guard let context else { return }
        llama_set_abort_callback(context, nil, nil)
        llama_free(context)
        self.context = nil
        Self.liveLock.withLock { Self.liveCount -= 1 }
    }

    /// Takes the turn snapshots of `old` (the context this one replaces after a failed decode): the same weights and options, so a snapshot
    /// restores here, and a re-read starts from the last good one instead of from nothing. Each is still checked against the prompt's hash.
    func adoptCheckpoints(from old: LlamaContext) async {
        let held = await old.turnCheckpoints
        systemCheckpoint = held.system; rollingCheckpoint = held.rolling; turnCheckpoint = held.turn
        beforeLastFrameCheckpoint = held.beforeLastFrame; userEndCheckpoint = held.userEnd
    }
    private var turnCheckpoints: (system: StateCheckpoint?, rolling: StateCheckpoint?, turn: StateCheckpoint?, beforeLastFrame: StateCheckpoint?, userEnd: StateCheckpoint?) {
        (systemCheckpoint, rollingCheckpoint, turnCheckpoint, beforeLastFrameCheckpoint, userEndCheckpoint)
    }

    /// Drops only these snapshots.
    func discardCheckpoints(_ kinds: Set<CheckpointKind>) {
        if kinds.contains(.system) { systemCheckpoint = nil }
        if kinds.contains(.rolling) { rollingCheckpoint = nil }
        if kinds.contains(.turn) { turnCheckpoint = nil }
        if kinds.contains(.beforeLastFrame) { beforeLastFrameCheckpoint = nil }
        if kinds.contains(.userEnd) { userEndCheckpoint = nil }
    }

    /// Drops the snapshots (a model swap frees the whole context anyway; tests use this to force a full prefill).
    func discardCheckpoints() {
        systemCheckpoint = nil
        rollingCheckpoint = nil
        turnCheckpoint = nil
        beforeLastFrameCheckpoint = nil
        jobs.build.system = nil
        jobs.build.rolling = nil
        userEndCheckpoint = nil
    }

    /// Forces the next prefill to start from scratch without touching the snapshots (test/harness parity runs).
    func invalidateKV() {
        prefixValid = false
        kvEntries = []; kvExtraCells = 0
    }

    private func finishPrefill(id: UInt64, total: Int, chunks: Int, started: UInt64, maxChunkMs: Double, chunkMs: [Double], cancelled: Bool, mode: PrefixMode, reused: Int) -> PrefillStats {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        let sorted = chunkMs.sorted()
        let spread = sorted.isEmpty ? "min_chunk_ms=0 median_chunk_ms=0" : "min_chunk_ms=\(String(format: "%.1f", sorted[0])) median_chunk_ms=\(String(format: "%.1f", sorted[sorted.count / 2]))"
        if cancelled {
            isDone = true
            prefixValid = false
            kvEntries = []; kvExtraCells = 0
            lastReason = .cancel
            logger.info("[llm.prefill] cancelled chunks=\(chunks) tokens=\(total) cancel_to_return_ms=\(String(format: "%.1f", cancelState.msSinceAbort)) \(spread) max_chunk_ms=\(String(format: "%.1f", maxChunkMs)) chunk_size=\(chunkSize)")
        } else {
            logger.info("[llm.prefill] chunks=\(chunks) tokens=\(total) ms=\(String(format: "%.0f", ms)) \(spread) max_chunk_ms=\(String(format: "%.1f", maxChunkMs)) chunk_size=\(chunkSize) n_ubatch=\(chunkSize) mode=\(mode.rawValue) reused=\(reused)")
        }
        return PrefillStats(id: id, tokens: total, chunks: chunks, ms: ms, maxChunkMs: maxChunkMs, cancelled: cancelled, mode: mode, reused: reused)
    }

    /// Raw piece bytes for `token`. Starts with `initialCapacity` bytes (128 in production); when llama
    /// reports the piece needs more it returns -(needed) and the call is retried with exactly that size.
    /// `retried` is true when that branch ran (A03/G1#10: forced by tests with a tiny initial capacity).
    static func pieceBytes(_ vocab: OpaquePointer, _ token: llama_token, initialCapacity: Int = 128, special: Bool = false) -> (bytes: [UInt8]?, retried: Bool) {
        var buf = [CChar](repeating: 0, count: max(1, initialCapacity))
        var n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, special)
        var retried = false
        if n < 0 {
            retried = true
            buf = [CChar](repeating: 0, count: Int(-n))
            n = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, special)
        }
        guard n >= 0 else { return (nil, retried) }
        return (buf[0..<Int(n)].map { UInt8(bitPattern: $0) }, retried)
    }

    /// Tokenizes `text` (no special tokens) and returns every token's raw piece bytes, plus how many pieces
    /// needed the buffer-retry branch. Test/harness hook for multi-byte and retry coverage.
    func pieces(of text: String, initialCapacity: Int = 128) -> (pieces: [[UInt8]], retries: Int) {
        var out: [[UInt8]] = []
        var retries = 0
        for t in Self.tokenize(vocab, text, addSpecial: false) {
            let r = Self.pieceBytes(vocab, t, initialCapacity: initialCapacity)
            if r.retried { retries += 1 }
            out.append(r.bytes ?? [])
        }
        return (out, retries)
    }

    /// Walks the whole vocabulary: every token's piece must come out identical whether the first buffer is
    /// 1 byte (always retries) or 128 bytes. Returns (tokens, maxPieceBytes, piecesOver128, mismatches).
    func scanVocabPieces() -> (tokens: Int, maxLen: Int, over128: Int, mismatches: Int) {
        let n = Int(llama_vocab_n_tokens(vocab))
        var maxLen = 0, over = 0, bad = 0
        for t in 0..<n {
            let a = Self.pieceBytes(vocab, llama_token(t), initialCapacity: 1)
            let b = Self.pieceBytes(vocab, llama_token(t), initialCapacity: 128)
            if a.bytes != b.bytes { bad += 1 }
            let len = a.bytes?.count ?? 0
            maxLen = max(maxLen, len)
            if len > 128 { over += 1 }
        }
        return (n, maxLen, over, bad)
    }

    /// Generate the next token for generation `id`. Returns the token's raw piece BYTES (a piece may be a
    /// fragment of a UTF-8 scalar: feed them through `Utf8StreamDecoder`), or nil if generation is
    /// complete or `id` is stale (superseded by a newer `completionInit`/`clear`). See `lastReason`.
    func completionLoop(id: UInt64) -> [UInt8]? {
        guard let context, let sampling else { return nil }
        guard id == generationID, !isDone else { return nil }
        if cancelState.isAborted || Task.isCancelled {
            stop(.cancel)
            return nil
        }
        if Int(nDecode) >= maxTokens {
            stop(.max)
            return nil
        }
        if Int(nCur) + kvExtraCells >= Int(llama_n_ctx(context)) {
            stop(.ctxFull)
            return nil
        }

        // V04d: once a call opener was generated the grammar chain (no repetition penalties) picks the tokens; the other
        // chain still sees every token (`llama_sampler_sample` accepts only on the chain it sampled with).
        let useGrammar = grammarChain != nil && grammarTriggered
        let newTokenId: llama_token
        if let forced = forcedToken {
            forcedToken = nil
            newTokenId = forced
            llama_sampler_accept(sampling, forced)
            if let grammarChain { llama_sampler_accept(grammarChain, forced) }
        } else {
            newTokenId = llama_sampler_sample(useGrammar ? grammarChain! : sampling, context, -1)
            if let grammarChain {
                if useGrammar { llama_sampler_accept(sampling, newTokenId) } else { llama_sampler_accept(grammarChain, newTokenId) }
            }
        }

        // Check for end of generation
        if llama_vocab_is_eog(vocab, newTokenId) {
            stop(.eog)
            return nil
        }
        noteTrigger(newTokenId)

        // Convert token to text
        guard let text = Self.pieceBytes(vocab, newTokenId, special: specialRender.contains(newTokenId)).bytes else {
            stop(.error)
            return nil
        }

        // Prepare next batch
        llama_batch_clear(&batch)
        llama_batch_add(&batch, capacity: batchCapacity, newTokenId, nCur, [0], true)

        nDecode += 1
        nCur += 1

        guard cancelState.enterDecode() else {
            stop(.cancel)
            return nil
        }
        var rc = llama_decode(context, batch)
        if rc == 1, hasSideSequence, sideInUse { discardJobs(); rc = llama_decode(context, batch) }   // no slot beside the build: it yields its cells
        cancelState.exitDecode()
        if rc != 0 {
            // Aborted (2) or any failure while a cancel/background abort is pending is a cancel, never decodeFailed.
            if rc == 2 || cancelState.isAborted { stop(.cancel) } else {
                logger.error("[llm.gen] decode_failed rc=\(rc) n_cur=\(nCur) footprint_mb=\(MemoryBudget.mb(MemoryBudget.footprint())) available_mb=\(MemoryBudget.mb(MemoryBudget.available()))")
                cancelState.markFailed()
                stop(.error)
            }
            return nil
        }
        kvEntries.append(.text(newTokenId))
        WorkProgress.tick()

        return text
    }

    /// Appends `text` to the live generation `id` as if the model had produced it (A05: force-closing an
    /// over-long think block). Tokenized with special tokens parsed, evaluated in one decode, `nCur` advanced;
    /// the next `completionLoop` samples from the logits of the last injected token. Returns the number of
    /// tokens injected (0 when stale, finished, aborted or the window has no room).
    @discardableResult
    func injectText(id: UInt64, _ text: String) -> Int {
        guard let context, id == generationID, !isDone else { return 0 }
        let toks = Self.tokenize(vocab, text, addSpecial: false)
        guard !toks.isEmpty, toks.count <= batchCapacity, Int(nCur) + kvExtraCells + toks.count < Int(llama_n_ctx(context)) else { return 0 }
        llama_batch_clear(&batch)
        for (i, t) in toks.enumerated() {
            llama_batch_add(&batch, capacity: batchCapacity, t, nCur + Int32(i), [0], i == toks.count - 1)
        }
        guard cancelState.enterDecode() else { stop(.cancel); return 0 }
        let rc = llama_decode(context, batch)
        cancelState.exitDecode()
        guard rc == 0 else {
            if rc == 2 || cancelState.isAborted { stop(.cancel) } else { stop(.error) }
            return 0
        }
        nCur += Int32(toks.count)
        // Keep the resident entries and the sampler history in step with the KV (prefix reuse / penalties).
        kvEntries.append(contentsOf: KVEntries.text(toks))
        if let sampling { for t in toks { llama_sampler_accept(sampling, t) } }
        // Text the app injects is never call syntax: once the grammar has started it must not be fed (llama.cpp aborts on text the grammar rejects).
        if let grammarChain, !grammarTriggered { for t in toks { llama_sampler_accept(grammarChain, t); noteTrigger(t) } }
        return toks.count
    }

    // MARK: Native tool calls (V04d)

    /// What a pass needs to constrain a call: the format's GBNF, the text that starts a call, and the control tokens that
    /// must show as text.
    struct ToolGrammarSpec: Sendable, Hashable {
        var grammar: String
        /// The text whose appearance starts the grammar (a single token when the literal is one, else the end of the generated text).
        var literal: String
        var specialTexts: [String]
    }

    /// Arms the lazy grammar for the generation `id` (after its prompt is in): a chain of the grammar and a greedy pick, apart
    /// from the main chain so a repetition penalty never bends the repeated syntax of a call. False when llama.cpp rejects
    /// the grammar (the pass then runs unconstrained; the parser still reads the call).
    @discardableResult
    func armToolGrammar(id: UInt64, _ spec: ToolGrammarSpec) -> Bool {
        disarmToolGrammar()
        guard id == generationID, !isDone, !spec.grammar.isEmpty, !spec.literal.isEmpty else { return false }
        let t0 = DispatchTime.now().uptimeNanoseconds
        if grammarTemplates[spec] == nil, let built = Self.makeLazyGrammar(vocab: vocab, spec) {
            if grammarTemplates.count >= 4 { for t in grammarTemplates.values { llama_sampler_free(t.sampler) }; grammarTemplates = [:] }
            grammarTemplates[spec] = built
        }
        guard let template = grammarTemplates[spec], let lazy = llama_sampler_clone(template.sampler) else {
            logger.error("[tool] grammar rejected by llama.cpp (chars=\(spec.grammar.count)): the call is not constrained")
            return false
        }
        let trigger = template.token
        logger.info("[tool] grammar armed ms=\(String(format: "%.1f", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6))")
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        llama_sampler_chain_add(chain, lazy)
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        grammarChain = chain
        grammarTriggered = false
        triggerToken = trigger
        triggerBytes = Array(spec.literal.utf8)
        triggerBuffer = []
        specialRender = Set(spec.specialTexts.compactMap { t in
            let k = Self.tokenize(vocab, t, addSpecial: false)
            return k.count == 1 ? k[0] : nil
        })
        return true
    }

    /// The lazy grammar sampler of `spec` and its trigger token (nil unless the literal is a single token). The trigger is that
    /// token, or generated text ending exactly with the literal (a pattern that must match the end of the output: a token that
    /// overshoots the literal never starts the grammar, so llama.cpp is never fed text the grammar cannot take).
    static func makeLazyGrammar(vocab: OpaquePointer, _ spec: ToolGrammarSpec) -> (sampler: UnsafeMutablePointer<llama_sampler>, token: llama_token?)? {
        let single = tokenize(vocab, spec.literal, addSpecial: false)
        var tokens: [llama_token] = single.count == 1 ? single : []
        let pattern = "[\\s\\S]*?(" + regexEscape(spec.literal) + ")"
        let lazy: UnsafeMutablePointer<llama_sampler>? = pattern.withCString { p in
            var patterns: [UnsafePointer<CChar>?] = [p]
            return patterns.withUnsafeMutableBufferPointer { pp in
                tokens.withUnsafeMutableBufferPointer { tp in
                    llama_sampler_init_grammar_lazy_patterns(vocab, spec.grammar, "root", pp.baseAddress, 1,
                                                             tp.isEmpty ? nil : tp.baseAddress, tp.count)
                }
            }
        }
        guard let lazy else { return nil }
        return (lazy, tokens.first)
    }

    /// Control tokens that must show as text on this pass (a call's `<|tool_call_start|>`), whether or not a grammar is armed.
    func setSpecialRender(_ texts: [String]) {
        specialRender = Set(texts.compactMap { t in
            let k = Self.tokenize(vocab, t, addSpecial: false)
            return k.count == 1 ? k[0] : nil
        })
    }

    func disarmToolGrammar() {
        if let grammarChain { llama_sampler_free(grammarChain) }
        grammarChain = nil
        grammarTriggered = false
        triggerToken = nil
        triggerBytes = []; triggerBuffer = []
        specialRender = []
    }

    /// The grammar is armed, and whether a call opener started it.
    var toolGrammarState: (armed: Bool, triggered: Bool) { (grammarChain != nil, grammarTriggered) }

    /// llama.cpp's trigger test, mirrored: the trigger token, or generated text that now ends with the trigger literal.
    private func noteTrigger(_ token: llama_token) {
        guard grammarChain != nil, !grammarTriggered else { return }
        if token == triggerToken { grammarTriggered = true; return }
        guard !triggerBytes.isEmpty, let piece = Self.pieceBytes(vocab, token, special: true).bytes else { return }
        triggerBuffer += piece
        if triggerBuffer.count > 4 * triggerBytes.count { triggerBuffer.removeFirst(triggerBuffer.count - 2 * triggerBytes.count) }
        if triggerBuffer.count >= triggerBytes.count, triggerBuffer.suffix(triggerBytes.count).elementsEqual(triggerBytes) { grammarTriggered = true }
    }

    private static func regexEscape(_ s: String) -> String {
        var o = ""
        for c in s { if "\\^$.|?*+()[]{}".contains(c) { o.append("\\") }; o.append(c) }
        return o
    }

    /// The model's own top choice for the next token of generation `id` (the first position of a reply, straight after the
    /// prompt): the token and its text, control tokens shown. Nothing is sampled or decoded.
    func topChoice(id: UInt64, force: Bool = false, forceOpener: Bool = true) -> (token: Int32, piece: String, pOpener: Double?)? {
        guard let context, id == generationID, !isDone else { return nil }
        if let d = storedDecision { return d }   // read at the last prompt token while the stub was prefilled with it
        if stubPrefilled { return nil }   // the last logits belong to the stub, not to the position the decision is read at
        guard let logits = llama_get_logits_ith(context, -1) else { return nil }
        guard let d = argmax(logits) else { return nil }
        forcedToken = force ? ((forceOpener ? openerToken : nil) ?? d.token) : nil
        return d
    }

    /// The first-position top choice read during the prefill (stub prefilled in the same batch); nil otherwise.
    private var storedDecision: (token: Int32, piece: String, pOpener: Double?)?
    private var stubPrefilled = false
    /// The call opener's own token (the first token of its tokenization): its probability is the decision.
    private var openerTokens: [llama_token] = []
    private var openerToken: llama_token? { openerTokens.first }

    /// Top choice, and the model's own probability (softmax of the logits read there) of the call opener's first token.
    private func argmax(_ logits: UnsafeMutablePointer<Float>) -> (token: Int32, piece: String, pOpener: Double?)? {
        let n = Int(llama_vocab_n_tokens(vocab))
        guard n > 0 else { return nil }
        var bestIndex: vDSP_Length = 0, topValue: Float = 0
        vDSP_maxvi(logits, 1, &topValue, &bestIndex, vDSP_Length(n))
        let t = Int32(bestIndex)
        var p: Double?
        if !openerTokens.isEmpty {
            var shifted = [Float](repeating: 0, count: n)
            var negTop = -topValue
            vDSP_vsadd(logits, 1, &negTop, &shifted, 1, vDSP_Length(n))
            var count = Int32(n)
            vvexpf(&shifted, shifted, &count)
            var sum: Float = 0
            vDSP_sve(shifted, 1, &sum, vDSP_Length(n))
            p = Double(openerTokens.reduce(Float(0)) { $0 + (Int($1) < n ? shifted[Int($1)] : 0) } / sum)
        }
        return (t, String(decoding: Self.pieceBytes(vocab, t, special: true).bytes ?? [], as: UTF8.self), p)
    }

    /// The vocabulary's BOS token id (-1 when it has none).
    var bosTokenID: Int32 { llama_vocab_bos(vocab) }

    /// Ends generation `id` because the caller matched a stop string (no-op for a stale id).
    func endGeneration(id: UInt64, reason: GenerationReason = .stop) {
        guard id == generationID, !isDone else { return }
        stop(reason)
    }

    /// Token ids `text` encodes to with special tokens parsed (`parse_special=true`); used by A04 tests/harness
    /// to prove the BOS appears exactly once and control markers map to single tokens.
    func tokenize(_ text: String, addSpecial: Bool) -> [Int32] {
        Self.tokenize(vocab, text, addSpecial: addSpecial)
    }

    private func stop(_ reason: GenerationReason) {
        isDone = true
        turnLive = false
        lastReason = reason
        if reason == .cancel || reason == .error { prefixValid = false; kvEntries = []; kvExtraCells = 0 }
        if reason == .cancel {
            logger.info("[llm.gen] cancel_to_return_ms=\(String(format: "%.1f", cancelState.msSinceAbort)) tokens=\(nDecode)")
        }
    }

    /// Tokens produced by the current generation.
    var generatedTokens: Int { Int(nDecode) }

    /// Request cancellation of the in-flight prefill/decode. Callable from any thread at any time
    /// (does not wait for the actor). The KV is considered dirty afterwards (R3-14).
    nonisolated func cancel() {
        cancelState.abort()
    }

    /// Check if generation is complete.
    var generationDone: Bool {
        isDone
    }

    /// Clear the context for a new conversation turn. Invalidates any in-flight generation id.
    func clear() {
        generationID &+= 1
        if let context, let memory = llama_get_memory(context) {
            llama_memory_clear(memory, false)
        }
        prefixValid = true
        kvEntries = []; kvExtraCells = 0
        nCur = 0
        nDecode = 0
        isDone = true
        turnLive = false
        discardJobs()
    }
}

// MARK: - Errors

enum LlamaContextError: LocalizedError {
    case modelLoadFailed
    case contextCreationFailed
    case promptTooLong
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .modelLoadFailed:
            return "Failed to load GGUF model file"
        case .contextCreationFailed:
            return "Failed to create llama.cpp context"
        case .promptTooLong:
            return "Prompt exceeds context window"
        case .decodeFailed:
            return "Token decode failed"
        }
    }
}
