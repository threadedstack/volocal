import Accelerate
import Foundation
import LlamaSwift

private let logger = VLog.logger("embed")

/// Lock-protected boolean readable from any thread.
final class AtomicFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func set(_ v: Bool) { lock.withLock { $0 = v } }
    var value: Bool { lock.withLock { $0 } }
}

struct EmbedderError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
    /// A backlog text gave way to a turn; it is embedded again at the next break.
    static let stopped = EmbedderError("stopped")
}

/// Stop request for backlog work, read by llama.cpp's abort callback between graph nodes. A query is never aborted.
/// `requested` belongs to one run of the embedding job (a stop of idle work) and ends with that run;
/// queries that want the model now are counted from their request until they reach the model, loaded or not. So a
/// stored text embedded outside the job (the newest user turn at query time) is refused by neither once they are over.
final class EmbedAbort: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (requested: false, honoured: false, queries: 0, run: 0, inRun: false))
    var requested: Bool { lock.withLock { $0.requested } }
    /// A run of the embedding job starts; the returned number names it in `stop(run:)` and `endRun(_:)`.
    func beginRun() -> Int {
        lock.withLock { $0.run += 1; $0.requested = false; $0.inRun = true; return $0.run }
    }
    /// Idle work was stopped during that run. A stop that arrives after the run ended changes nothing.
    func stop(run: Int) {
        lock.withLock { if $0.run == run { $0.requested = true } }
    }
    func endRun(_ run: Int) {
        lock.withLock { if $0.run == run { $0.run += 1; $0.requested = false; $0.inRun = false } }
    }
    /// The model is being freed: the run in progress, if any, stops at once.
    func stopRun() {
        lock.withLock { if $0.inRun { $0.requested = true } }
    }
    var queryWaiting: Bool { lock.withLock { $0.queries > 0 } }
    /// A query asks for the model: stored texts give way until it has reached it.
    func queryRequested() {
        lock.withLock { $0.queries += 1 }
    }
    /// That query has reached the model (or found it freed).
    func queryArrived() {
        lock.withLock { $0.queries = max(0, $0.queries - 1) }
    }
    /// A stored text must give way: idle work was stopped, or a query waits.
    var stored: Bool { lock.withLock { $0.requested || $0.queries > 0 } }
    fileprivate var honoured: Bool {
        get { lock.withLock { $0.honoured } }
        set { lock.withLock { $0.honoured = newValue } }
    }
    fileprivate var shouldAbort: Bool { lock.withLock { ($0.requested || $0.queries > 0) && $0.honoured } }
}

/// The search embedding model (context plan 4.9): its own small llama model and context on the CPU, embeddings on,
/// CLS pooling, vectors L2-normalised here. From `LlamaContext` it shares only the reference-counted backend.
actor MemoryEmbedder: QueryEmbedding {
    static let shared = MemoryEmbedder()

    nonisolated let modelID = EmbedderModel.modelID
    /// True while the model is loaded; read without waiting for the actor, so a search never waits for a load.
    nonisolated let loadedFlag = AtomicFlag()
    nonisolated let abort = EmbedAbort()
    /// A search found the model not loaded: it is loaded in the next break.
    nonisolated let wanted = AtomicFlag()

    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var batch: llama_batch?
    private var vocab: OpaquePointer?
    private(set) var dims = 0
    private(set) var maxTokens = 0
    /// Measured around the last load: time, and growth of the app's memory footprint.
    private(set) var loadMs = 0.0
    private(set) var residentBytes: UInt64 = 0
    private(set) var textsEmbedded = 0
    private(set) var embedMsTotal = 0.0
    private(set) var lastEmbedMs = 0.0

    var isLoaded: Bool { context != nil }

    /// Loads the model file. Safe to call again.
    func load(path: String) throws {
        guard context == nil else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let before = MemoryBudget.footprint()
        LlamaContext.retainBackend()
        var mp = llama_model_default_params()
        mp.n_gpu_layers = 0   // CPU: the GPU and the Neural Engine stay with the chat model, STT and TTS
        guard let model = llama_model_load_from_file(path, mp) else {
            LlamaContext.releaseBackend()
            throw EmbedderError("the embedding model could not be loaded")
        }
        let nCtx = min(512, max(16, Int(llama_model_n_ctx_train(model))))
        var cp = llama_context_default_params()
        cp.n_ctx = UInt32(nCtx)
        cp.n_batch = UInt32(nCtx)
        cp.n_ubatch = UInt32(nCtx)   // an encoder takes the whole text in one physical batch
        cp.n_seq_max = 1
        cp.n_threads = Int32(EmbedderModel.threads)
        cp.n_threads_batch = Int32(EmbedderModel.threads)
        cp.embeddings = true
        cp.pooling_type = LLAMA_POOLING_TYPE_CLS
        cp.offload_kqv = false
        cp.op_offload = false
        cp.no_perf = true
        guard let context = llama_init_from_model(model, cp) else {
            llama_model_free(model)
            LlamaContext.releaseBackend()
            throw EmbedderError("the embedding context could not be created")
        }
        llama_set_abort_callback(context, { data in
            guard let data else { return false }
            return Unmanaged<EmbedAbort>.fromOpaque(data).takeUnretainedValue().shouldAbort
        }, Unmanaged.passUnretained(abort).toOpaque())
        self.model = model
        self.context = context
        vocab = llama_model_get_vocab(model)
        batch = llama_batch_init(Int32(nCtx), 0, 1)
        dims = Int(llama_model_n_embd(model))
        maxTokens = nCtx
        loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let after = MemoryBudget.footprint()
        residentBytes = after > before ? after - before : 0
        MemoryBudget.recordDelta("embedder", before: before, after: after)
        loadedFlag.set(true)
        logger.info("[embed] loaded dims=\(self.dims) n_ctx=\(nCtx) threads=\(EmbedderModel.threads) load_ms=\(Int(self.loadMs)) resident_mb=\(MemoryBudget.mb(self.residentBytes))")
    }

    /// Frees the model (memory warning, background, model removed). Vectors already written stay in the store.
    func free() {
        guard let context, let model else { return }
        loadedFlag.set(false)
        llama_set_abort_callback(context, nil, nil)
        if let batch { llama_batch_free(batch) }
        llama_free(context)
        llama_model_free(model)
        LlamaContext.releaseBackend()
        self.context = nil; self.model = nil; batch = nil; vocab = nil
        logger.info("[embed] freed texts=\(self.textsEmbedded)")
    }

    /// A query counted by `queryRequested()`: it stops counting as waiting once it is here, whatever happens next.
    private func embedRequestedQuery(_ text: String) throws -> [Float] {
        abort.queryArrived()
        return try embed(text, query: true)
    }

    nonisolated func embedQuery(_ text: String) async -> [Float]? {
        guard loadedFlag.value else {
            if !wanted.value {
                wanted.set(true)
                NotificationCenter.default.post(name: .searchModelWanted, object: nil)
            }
            return nil
        }
        abort.queryRequested()   // a backlog text gives way to the query; the embedding job takes it up again
        return try? await embedRequestedQuery(text)
    }

    /// The L2-normalised vector of `text`. A query gets the model's search prefix; stored texts are embedded as they
    /// are. Text beyond the model's input size is cut. A stored text stops with `EmbedderError.stopped` when
    /// idle work was stopped or a query waits for the model.
    func embed(_ text: String, query: Bool) throws -> [Float] {
        guard let context, let vocab, let batch else { throw EmbedderError("the embedding model is not loaded") }
        if !query, abort.stored { throw EmbedderError.stopped }
        let t0 = CFAbsoluteTimeGetCurrent()
        var tokens = Self.tokenize(vocab, query ? EmbedderModel.queryPrefix + text : text)
        guard !tokens.isEmpty else { throw EmbedderError("nothing to embed") }
        if tokens.count > maxTokens, let last = tokens.last {
            tokens = Array(tokens.prefix(maxTokens - 1)) + [last]   // keep the closing token
        }
        for (i, t) in tokens.enumerated() {
            batch.token[i] = t
            batch.pos[i] = llama_pos(i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]![0] = 0
            batch.logits[i] = 1
        }
        var b = batch
        b.n_tokens = Int32(tokens.count)
        abort.honoured = !query
        let rc: Int32
        if let memory = llama_get_memory(context) {
            llama_memory_clear(memory, true)
            rc = llama_decode(context, b)
        } else {
            rc = llama_encode(context, b)   // an encoder-only model has no memory to decode into
        }
        abort.honoured = false
        guard rc == 0 else {
            if !query, abort.stored { throw EmbedderError.stopped }
            throw EmbedderError("embedding failed rc=\(rc)")
        }
        guard let out = llama_get_embeddings_seq(context, 0) else { throw EmbedderError("no embedding returned") }
        var v = [Float](UnsafeBufferPointer(start: out, count: dims))
        Self.normalize(&v)
        lastEmbedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        embedMsTotal += lastEmbedMs
        textsEmbedded += 1
        return v
    }

    /// How many word pieces the model's tokenizer splits each word into, special tokens left out; nil while the model is not loaded.
    /// `async` like the protocol requirement: a sync method here would lose, in an async caller, to the protocol's default (which answers nil).
    func wordPieces(_ words: [String]) async -> [Int]? {
        guard let vocab else { return nil }
        return words.map { word in
            let utf8 = Array(word.utf8CString.dropLast())
            guard !utf8.isEmpty else { return 0 }
            let need = -llama_tokenize(vocab, utf8, Int32(utf8.count), nil, 0, false, false)
            return max(0, Int(need))
        }
    }

    var snapshot: [String: Any] {
        ["loaded": isLoaded, "dims": dims, "maxTokens": maxTokens, "loadMs": loadMs, "residentMB": MemoryBudget.mb(residentBytes),
         "texts": textsEmbedded, "lastEmbedMs": lastEmbedMs,
         "meanEmbedMs": textsEmbedded > 0 ? embedMsTotal / Double(textsEmbedded) : 0, "threads": EmbedderModel.threads]
    }

    /// Scales `v` to length 1 (a zero vector stays zero).
    static func normalize(_ v: inout [Float]) {
        var sum: Float = 0
        vDSP_svesq(v, 1, &sum, vDSP_Length(v.count))
        var norm = sum.squareRoot()
        guard norm > 0 else { return }
        vDSP_vsdiv(v, 1, &norm, &v, 1, vDSP_Length(v.count))
    }

    private static func tokenize(_ vocab: OpaquePointer, _ text: String) -> [llama_token] {
        let utf8 = Array(text.utf8CString.dropLast())
        guard !utf8.isEmpty else { return [] }
        let need = -llama_tokenize(vocab, utf8, Int32(utf8.count), nil, 0, true, false)
        guard need > 0 else { return [] }
        var tokens = [llama_token](repeating: 0, count: Int(need))
        let n = llama_tokenize(vocab, utf8, Int32(utf8.count), &tokens, need, true, false)
        return n > 0 ? Array(tokens.prefix(Int(n))) : []
    }
}

extension Notification.Name {
    /// A search found the embedding model not loaded: idle work loads it in the next break.
    static let searchModelWanted = Notification.Name("volocal.searchModelWanted")
}
