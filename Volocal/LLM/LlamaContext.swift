import Foundation
import LlamaSwift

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

struct PrefillStats: Sendable {
    let id: UInt64
    let tokens: Int
    let chunks: Int
    let ms: Double
    let maxChunkMs: Double
    let cancelled: Bool
}

/// Initial-context parameters (A05 grows this into the full `ContextInitParams`).
struct LlamaLoadOptions: Sendable {
    var contextSize: UInt32 = 2048
    var nBatch: UInt32 = 512
    /// R3-23: prefill is chunked at n_ubatch (<= 128) so cancel latency is bounded by one chunk.
    var nUBatch: UInt32 = 128
    /// nil = random seed each turn; a value makes sampling reproducible (tests, A05).
    var seed: UInt32? = nil
    var vocabOnly = false
}

// MARK: - LlamaContext Actor

/// Thread-safe actor wrapping the llama.cpp C API for on-device LLM inference.
/// Based on the official llama.cpp SwiftUI example (LibLlama.swift).
actor LlamaContext {
    private var model: OpaquePointer
    private var context: OpaquePointer?
    private var vocab: OpaquePointer
    private var sampling: UnsafeMutablePointer<llama_sampler>?
    private var batch: llama_batch
    private let batchCapacity: Int
    private let chunkSize: Int
    private var tokensList: [llama_token]
    private var nCur: Int32 = 0
    private var nDecode: Int32 = 0
    private var isDone: Bool = false
    private var maxTokens: Int = 512
    private var seed: UInt32?

    /// Incremented by every `completionInit`/`clear()`; `completionLoop(id:)` yields nothing for a stale id.
    private(set) var generationID: UInt64 = 0
    /// False after an abort/cancel: the KV cache holds a partial prompt/reply and must not be reused (R3-14).
    private(set) var prefixValid = true
    private(set) var lastReason: GenerationReason?

    nonisolated let cancelState = LlamaCancelState()
    nonisolated let contextSize: Int

    // Static ref-counted backend init/free — called once, not per instance
    private static var backendRefCount = 0
    private static let backendLock = NSLock()

    private static func retainBackend() {
        backendLock.lock()
        defer { backendLock.unlock() }
        if backendRefCount == 0 {
            llama_backend_init()
        }
        backendRefCount += 1
    }

    private static func releaseBackend() {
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
    static func create(path: String, contextSize: UInt32 = 2048) throws -> LlamaContext {
        var o = LlamaLoadOptions()
        o.contextSize = contextSize
        return try create(path: path, options: o)
    }

    static func create(path: String, options: LlamaLoadOptions) throws -> LlamaContext {
        retainBackend()

        var modelParams = llama_model_default_params()
        #if targetEnvironment(simulator)
        modelParams.n_gpu_layers = 0
        #else
        modelParams.n_gpu_layers = 99 // Offload all layers to Metal GPU
        #endif
        modelParams.vocab_only = options.vocabOnly

        guard let model = llama_model_load_from_file(path, modelParams) else {
            releaseBackend()
            throw LlamaContextError.modelLoadFailed
        }

        if options.vocabOnly {
            return LlamaContext(model: model, context: nil, options: options)
        }

        var ctxParams = llama_context_default_params()
        ctxParams.n_ctx = options.contextSize
        ctxParams.n_batch = options.nBatch
        ctxParams.n_ubatch = min(options.nUBatch, options.nBatch)
        let threadCount = Int32(max(1, min(8, ProcessInfo.processInfo.processorCount - 2)))
        ctxParams.n_threads = threadCount
        ctxParams.n_threads_batch = threadCount

        guard let context = llama_init_from_model(model, ctxParams) else {
            llama_model_free(model)
            releaseBackend()
            throw LlamaContextError.contextCreationFailed
        }

        return LlamaContext(model: model, context: context, options: options)
    }

    private init(model: OpaquePointer, context: OpaquePointer?, options: LlamaLoadOptions) {
        self.modelSizeBytes = UInt64(llama_model_size(model))
        self.model = model
        self.context = context
        self.tokensList = []
        self.batchCapacity = Int(options.nBatch)
        self.chunkSize = max(1, Int(min(options.nUBatch, options.nBatch)))
        self.contextSize = Int(options.contextSize)
        self.seed = options.seed
        self.batch = llama_batch_init(Int32(options.nBatch), 0, 1)
        self.vocab = llama_model_get_vocab(model)
        if let context {
            // Cooperative abort on the CPU path; the between-chunk checks are the guaranteed mechanism.
            llama_set_abort_callback(context, { data in
                guard let data else { return false }
                return Unmanaged<LlamaCancelState>.fromOpaque(data).takeUnretainedValue().isAborted
            }, Unmanaged.passUnretained(cancelState).toOpaque())
            self.sampling = Self.makeSampler(vocab: vocab, seed: options.seed)
        }
    }

    /// Qwen3.5 recommended non-thinking sampler chain (A05 replaces the fixed values with `SamplingParams`).
    private static func makeSampler(vocab: OpaquePointer, seed: UInt32?) -> UnsafeMutablePointer<llama_sampler> {
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        llama_sampler_chain_add(chain, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab), 64, 1.0, 0.0, 2.0))  // presence_penalty=2.0
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(20))
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(1.0, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_min_p(0.0, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(1.0))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(seed ?? UInt32(LLAMA_DEFAULT_SEED)))
        return chain
    }

    deinit {
        if let sampling { llama_sampler_free(sampling) }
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

    /// Number of tokens `text` encodes to (special tokens parsed, no BOS), 0 for empty text.
    func tokenCount(_ text: String) -> Int {
        Self.tokenize(vocab, text, addSpecial: false).count
    }

    private static func tokenize(_ vocab: OpaquePointer, _ text: String, addSpecial: Bool) -> [llama_token] {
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

    static let fitSlackTokens = 8

    /// Fits a ChatML-style prompt into `n_ctx - maxTokens` (see `PromptFitter`), using the loaded tokenizer.
    func fitPrompt(_ input: PromptFitter.Input, maxTokens: Int) -> PromptFitter.Output {
        // Slack: the fitter counts parts without BOS/boundary merges, completionInit tokenizes the whole text.
        let budget = max(8, contextSize - maxTokens - Self.fitSlackTokens)
        return PromptFitter.fit(input, budget: budget) { [vocab] in Self.tokenize(vocab, $0, addSpecial: false).count }
    }

    // MARK: Generation

    /// Tokenize and evaluate the prompt in chunks of `n_ubatch`, preparing for token generation.
    /// Cancel is honoured between every chunk. Returns stats; `cancelled` is true when aborted.
    /// The returned `id` must be passed to `completionLoop(id:)`.
    @discardableResult
    func completionInit(text: String, maxTokens: Int = 512, addSpecial: Bool = true) throws -> PrefillStats {
        guard let context else { throw LlamaContextError.contextCreationFailed }
        generationID &+= 1
        let id = generationID
        cancelState.rearm()
        isDone = false
        lastReason = nil
        nCur = 0
        nDecode = 0
        self.maxTokens = max(1, maxTokens)

        // New turn: fresh KV and a freshly seeded sampler (random unless a fixed seed is configured).
        if let memory = llama_get_memory(context) { llama_memory_clear(memory, false) }
        prefixValid = true
        if let sampling { llama_sampler_free(sampling) }
        sampling = Self.makeSampler(vocab: vocab, seed: seed)

        // `addSpecial` is false when the rendered template already starts with its BOS (no double BOS).
        tokensList = Self.tokenize(vocab, text, addSpecial: addSpecial)
        guard !tokensList.isEmpty else {
            throw LlamaContextError.decodeFailed
        }
        let nCtx = Int(llama_n_ctx(context))
        guard tokensList.count < nCtx else {
            throw LlamaContextError.promptTooLong
        }
        // Never let the reply overrun the window.
        let room = nCtx - tokensList.count
        if room < self.maxTokens {
            logger.warning("[llm.prefill] reply_clamped requested=\(self.maxTokens) room=\(room) prompt_tokens=\(tokensList.count) n_ctx=\(nCtx)")
        }
        self.maxTokens = min(self.maxTokens, room)

        let started = DispatchTime.now().uptimeNanoseconds
        var maxChunkMs = 0.0
        var chunks = 0
        var pos = 0
        let total = tokensList.count
        while pos < total {
            if cancelState.isAborted || Task.isCancelled || id != generationID {
                return finishPrefill(id: id, total: total, chunks: chunks, started: started, maxChunkMs: maxChunkMs, cancelled: true)
            }
            let end = min(pos + chunkSize, total)
            llama_batch_clear(&batch)
            for i in pos..<end {
                let ok = llama_batch_add(&batch, capacity: batchCapacity, tokensList[i], Int32(i), [0], i == total - 1)
                precondition(ok, "chunk exceeds batch capacity")  // chunkSize <= n_batch by construction
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            guard cancelState.enterDecode() else {
                return finishPrefill(id: id, total: total, chunks: chunks, started: started, maxChunkMs: maxChunkMs, cancelled: true)
            }
            let rc = llama_decode(context, batch)
            cancelState.exitDecode()
            maxChunkMs = max(maxChunkMs, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            chunks += 1
            if rc == 2 || (rc != 0 && cancelState.isAborted) {
                return finishPrefill(id: id, total: total, chunks: chunks, started: started, maxChunkMs: maxChunkMs, cancelled: true)
            }
            guard rc >= 0 else {
                prefixValid = false
                logger.error("[llm.prefill] decode_failed rc=\(rc) chunk=\(chunks) tokens=\(total)")
                throw LlamaContextError.decodeFailed
            }
            pos = end
        }

        nCur = Int32(total)
        return finishPrefill(id: id, total: total, chunks: chunks, started: started, maxChunkMs: maxChunkMs, cancelled: false)
    }

    private func finishPrefill(id: UInt64, total: Int, chunks: Int, started: UInt64, maxChunkMs: Double, cancelled: Bool) -> PrefillStats {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        if cancelled {
            isDone = true
            prefixValid = false
            lastReason = .cancel
            logger.info("[llm.prefill] cancelled chunks=\(chunks) tokens=\(total) cancel_to_return_ms=\(String(format: "%.1f", cancelState.msSinceAbort)) max_chunk_ms=\(String(format: "%.1f", maxChunkMs))")
        } else {
            logger.info("[llm.prefill] chunks=\(chunks) tokens=\(total) ms=\(String(format: "%.0f", ms)) max_chunk_ms=\(String(format: "%.1f", maxChunkMs)) n_ubatch=\(chunkSize)")
        }
        return PrefillStats(id: id, tokens: total, chunks: chunks, ms: ms, maxChunkMs: maxChunkMs, cancelled: cancelled)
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
        if Int(nCur) >= Int(llama_n_ctx(context)) {
            stop(.ctxFull)
            return nil
        }

        let newTokenId = llama_sampler_sample(sampling, context, -1)

        // Check for end of generation
        if llama_vocab_is_eog(vocab, newTokenId) {
            stop(.eog)
            return nil
        }

        // Convert token to text
        var buf = [CChar](repeating: 0, count: 128)
        var nChars = llama_token_to_piece(vocab, newTokenId, &buf, Int32(buf.count), 0, false)
        if nChars < 0 {   // buffer too small: llama returns -(needed size)
            buf = [CChar](repeating: 0, count: Int(-nChars))
            nChars = llama_token_to_piece(vocab, newTokenId, &buf, Int32(buf.count), 0, false)
        }
        guard nChars >= 0 else {
            stop(.error)
            return nil
        }
        let text = buf[0..<Int(nChars)].map { UInt8(bitPattern: $0) }

        // Prepare next batch
        llama_batch_clear(&batch)
        llama_batch_add(&batch, capacity: batchCapacity, newTokenId, nCur, [0], true)

        nDecode += 1
        nCur += 1

        guard cancelState.enterDecode() else {
            stop(.cancel)
            return nil
        }
        let rc = llama_decode(context, batch)
        cancelState.exitDecode()
        if rc != 0 {
            // Aborted (2) or any failure while a cancel/background abort is pending is a cancel, never decodeFailed.
            if rc == 2 || cancelState.isAborted { stop(.cancel) } else {
                logger.error("[llm.gen] decode_failed rc=\(rc) n_cur=\(nCur)")
                stop(.error)
            }
            return nil
        }

        return text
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
        lastReason = reason
        if reason == .cancel || reason == .error { prefixValid = false }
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
        nCur = 0
        nDecode = 0
        isDone = true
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
