import Foundation
import LlamaSwift

private let logger = VLog.logger("llm")

// C01 (context plan 4.4): the engine primitives the background build is proven on. They work on raw llama.cpp handles,
// separate from `LlamaContext`, so a probe can hold several sequences or several contexts on one set of weights without
// touching a turn's state. C02 builds the real build on these: a second sequence in a unified buffer, an in-place trim with
// a position shift, a second context on the same weights, and the three ways a prompt moves to sequence 0.

/// Stop flag a probe read checks between prefill chunks (the job stop flag of 4.4, set from any thread).
final class ProbeStop: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var setAt: UInt64 = 0

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); if !flag { setAt = DispatchTime.now().uptimeNanoseconds }; flag = true; lock.unlock() }
    func clear() { lock.lock(); flag = false; setAt = 0; lock.unlock() }
    /// Nanoseconds-clock time of `set()`, 0 when not set.
    var setTime: UInt64 { lock.lock(); defer { lock.unlock() }; return setAt }
}

enum ProbeError: LocalizedError {
    case modelLoad, contextCreate, tokenize, decode(Int32)

    var errorDescription: String? {
        switch self {
        case .modelLoad: return "probe: model load failed"
        case .contextCreate: return "probe: context creation failed"
        case .tokenize: return "probe: tokenize failed"
        case .decode(let rc): return "probe: decode failed rc=\(rc)"
        }
    }
}

/// One set of weights; any number of `ProbeContext`s share it.
final class ProbeModel {
    let model: OpaquePointer
    let vocab: OpaquePointer
    let vocabSize: Int
    let weightsBytes: UInt64
    let trained: Int
    /// Sliding-window attention window (0 = none): such a cache refuses partial trims unless it is the full-size one.
    let swaWindow: Int
    let isRecurrent: Bool

    init(path: String, useMmap: Bool = true) throws {
        LlamaContext.retainBackend()
        var p = llama_model_default_params()
        #if targetEnvironment(simulator)
        p.n_gpu_layers = 0
        #else
        p.n_gpu_layers = Int32(ContextInitParams().nGpuLayers)
        #endif
        p.load_mode = useMmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE
        guard let m = llama_model_load_from_file(path, p) else { LlamaContext.releaseBackend(); throw ProbeError.modelLoad }
        model = m
        vocab = llama_model_get_vocab(m)
        vocabSize = Int(llama_vocab_n_tokens(llama_model_get_vocab(m)))
        weightsBytes = UInt64(llama_model_size(m))
        trained = Int(llama_model_n_ctx_train(m))
        swaWindow = Int(llama_model_n_swa(m))
        isRecurrent = llama_model_is_recurrent(m) || llama_model_is_hybrid(m)
    }

    deinit {
        llama_model_free(model)
        LlamaContext.releaseBackend()
    }

    func tokenize(_ text: String, addSpecial: Bool = false) -> [Int32] {
        let utf8 = text.utf8CString
        let len = Int32(utf8.count - 1)
        guard len > 0 else { return [] }
        let required = utf8.withUnsafeBufferPointer { llama_tokenize(vocab, $0.baseAddress, len, nil, 0, addSpecial, true) }
        let n = abs(required)
        guard n > 0 else { return [] }
        var out = [llama_token](repeating: 0, count: Int(n))
        let actual = utf8.withUnsafeBufferPointer { llama_tokenize(vocab, $0.baseAddress, len, &out, n, addSpecial, true) }
        return Array(out.prefix(max(0, Int(actual))))
    }

    func isEOG(_ t: Int32) -> Bool { llama_vocab_is_eog(vocab, t) }

    /// A context on these weights. `params.nCtx` is the total cell count (shared by all sequences when `kvUnified`).
    func makeContext(_ params: ContextInitParams) throws -> ProbeContext {
        try ProbeContext(self, params: params)
    }
}

/// The result of one read of tokens into a sequence.
struct ProbeRead {
    var tokens = 0
    var done = 0
    var chunks = 0
    var ms = 0.0
    var maxChunkMs = 0.0
    var stopped = false
    var tokensPerSecond: Double { ms > 0 ? Double(done) / (ms / 1000) : 0 }
}

/// A greedy generation: the tokens, the time to the first one and the decode speed after it.
struct ProbeGeneration {
    var tokens: [Int32] = []
    var firstTokenMs = 0.0
    var decodeTokensPerSecond = 0.0
}

final class ProbeContext {
    let owner: ProbeModel
    let ctx: OpaquePointer
    let nCtx: Int
    let chunk: Int
    let nSeqMax: Int
    let unified: Bool
    /// Footprint growth (MB) across context creation.
    let createdMB: Double
    private var batch: llama_batch
    private let batchCapacity: Int

    init(_ owner: ProbeModel, params raw: ContextInitParams) throws {
        let p = raw.normalized()
        var c = llama_context_default_params()
        let ub = p.resolvedNUBatch(vocabSize: owner.vocabSize)
        let threads = p.resolvedThreads()
        c.n_ctx = UInt32(p.nCtx)
        c.n_batch = UInt32(p.nBatch)
        c.n_ubatch = UInt32(ub)
        c.n_threads = Int32(threads.gen)
        c.n_threads_batch = Int32(threads.batch)
        c.n_seq_max = UInt32(p.nSeqMax)
        c.kv_unified = p.kvUnified
        if let full = p.swaFull { c.swa_full = full }
        func ggml(_ t: KVCacheType) -> ggml_type {
            switch t { case .f16: return GGML_TYPE_F16; case .q8_0: return GGML_TYPE_Q8_0; case .q4_0: return GGML_TYPE_Q4_0 }
        }
        c.type_k = ggml(p.cacheTypeK)
        c.type_v = ggml(p.cacheTypeV)
        switch p.flashAttn {
        case .auto: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        case .enabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        case .disabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
        }
        let before = MemoryBudget.footprint()
        guard let made = llama_init_from_model(owner.model, c) else { throw ProbeError.contextCreate }
        let after = MemoryBudget.footprint()
        self.owner = owner
        ctx = made
        nCtx = Int(llama_n_ctx(made))
        chunk = max(1, min(ub, p.nBatch))
        nSeqMax = p.nSeqMax
        unified = p.kvUnified
        createdMB = after > before ? MemoryBudget.mb(after - before) : 0
        batchCapacity = p.nBatch
        batch = llama_batch_init(Int32(p.nBatch), 0, 1)
    }

    deinit {
        llama_batch_free(batch)
        llama_free(ctx)
    }

    private var mem: llama_memory_t? { llama_get_memory(ctx) }

    // MARK: Sequences

    /// `llama_memory_seq_rm`: false when the cache refuses a partial removal.
    @discardableResult
    func seqRm(_ seq: Int32, from p0: Int, to p1: Int = -1) -> Bool {
        guard let m = mem else { return false }
        return llama_memory_seq_rm(m, seq, Int32(p0), Int32(p1))
    }

    func seqAdd(_ seq: Int32, from p0: Int, to p1: Int = -1, delta: Int) {
        guard let m = mem else { return }
        llama_memory_seq_add(m, seq, Int32(p0), Int32(p1), Int32(delta))
    }

    func seqCopy(from src: Int32, to dst: Int32) {
        guard let m = mem else { return }
        llama_memory_seq_cp(m, src, dst, -1, -1)
    }

    var canShift: Bool { mem.map { llama_memory_can_shift($0) } ?? false }
    func seqPosMax(_ seq: Int32) -> Int { mem.map { Int(llama_memory_seq_pos_max($0, seq)) } ?? -1 }
    func seqPosMin(_ seq: Int32) -> Int { mem.map { Int(llama_memory_seq_pos_min($0, seq)) } ?? -1 }

    func clear() { if let m = mem { llama_memory_clear(m, true) } }

    /// Removes every cell of `seq` (a whole sequence never fails).
    func clearSeq(_ seq: Int32) { _ = seqRm(seq, from: 0, to: -1) }

    // MARK: State copy

    /// Bytes a snapshot of `seq` would take, without making one (`llama_state_seq_get_size`).
    func stateSize(_ seq: Int32) -> Int { llama_state_seq_get_size(ctx, seq) }

    /// A snapshot of one sequence (`llama_state_seq_get_data`).
    func stateGet(_ seq: Int32) -> (data: [UInt8], ms: Double)? {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let size = llama_state_seq_get_size(ctx, seq)
        guard size > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        let wrote = data.withUnsafeMutableBufferPointer { llama_state_seq_get_data(ctx, $0.baseAddress, $0.count, seq) }
        guard wrote == size else { return nil }
        return (data, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    }

    /// Restores a snapshot into `seq` (`llama_state_seq_set_data`); the sequence is emptied first. nil when the cache refuses it.
    func stateSet(_ data: [UInt8], into seq: Int32) -> Double? {
        let t0 = DispatchTime.now().uptimeNanoseconds
        clearSeq(seq)
        let wrote = data.withUnsafeBufferPointer { llama_state_seq_set_data(ctx, $0.baseAddress, $0.count, seq) }
        guard wrote > 0 else { return nil }
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }

    // MARK: Reading and generating

    /// Reads `tokens` into `seq` at positions `pos...`, in chunks of `n_ubatch`; the last token carries the logits.
    /// `stop` is checked before every chunk.
    func read(_ tokens: [Int32], seq: Int32, from pos: Int, stop: ProbeStop? = nil) throws -> ProbeRead {
        var r = ProbeRead()
        r.tokens = tokens.count
        let t0 = DispatchTime.now().uptimeNanoseconds
        var i = 0
        while i < tokens.count {
            if stop?.isSet == true { r.stopped = true; break }
            let end = min(tokens.count, i + chunk)
            batch.n_tokens = 0
            for j in i..<end {
                let k = Int(batch.n_tokens)
                batch.token[k] = tokens[j]
                batch.pos[k] = Int32(pos + j)
                batch.n_seq_id[k] = 1
                batch.seq_id[k]![0] = seq
                batch.logits[k] = j == tokens.count - 1 ? 1 : 0
                batch.n_tokens += 1
            }
            let c0 = DispatchTime.now().uptimeNanoseconds
            let rc = llama_decode(ctx, batch)
            llama_synchronize(ctx)   // decode returns before the GPU is done: a chunk is timed to its end
            guard rc == 0 else { throw ProbeError.decode(rc) }
            r.maxChunkMs = max(r.maxChunkMs, Double(DispatchTime.now().uptimeNanoseconds - c0) / 1e6)
            r.chunks += 1
            r.done += end - i
            i = end
        }
        r.ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        return r
    }

    /// Reads a prompt that carries image chunks (V02) into `seq` from position `nPast0`: text runs in chunks, each image through
    /// the projector's own decode on that sequence. Returns the next position, the time and each image's decode time.
    func readChunks(_ pc: PromptChunks, vision: VisionContext, seq: Int32, from nPast0: Int) throws -> (nPast: Int, ms: Double, imageMs: [Double]) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var nPast = nPast0
        var imageMs: [Double] = []
        var run: [Int32] = []
        func flush() throws {
            guard !run.isEmpty else { return }
            _ = try read(run, seq: seq, from: nPast)
            nPast += run.count
            run = []
        }
        for (i, e) in pc.entries.enumerated() {
            switch e {
            case .text(let t): run.append(t)
            case .image(let id, _, _):
                try flush()
                guard let chunkPtr = pc.imageChunks[i] else { throw ProbeError.tokenize }
                let c0 = DispatchTime.now().uptimeNanoseconds
                let r = try vision.decodeImage(chunk: chunkPtr, id: id, lctx: ctx, nPast: nPast, nBatch: chunk, seq: seq)
                llama_synchronize(ctx)   // the image decode is timed to the end of its GPU work
                guard r.rc == 0 else { throw ProbeError.decode(r.rc) }
                imageMs.append(Double(DispatchTime.now().uptimeNanoseconds - c0) / 1e6)
                nPast = r.newNPast
            }
        }
        try flush()
        return (nPast, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6, imageMs)
    }

    /// Greedy continuation of `seq` from position `pos` (the sequence's last read token carries the logits). With `stopAtEOG` false the
    /// end-of-generation token does not stop it, so a speed measurement always decodes `maxTokens` tokens.
    func generate(seq: Int32, from pos: Int, maxTokens: Int, stopAtEOG: Bool = true) throws -> ProbeGeneration {
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        defer { llama_sampler_free(chain) }
        var g = ProbeGeneration()
        let t0 = DispatchTime.now().uptimeNanoseconds
        var tFirst = t0
        var at = pos
        while g.tokens.count < maxTokens {
            let t = llama_sampler_sample(chain, ctx, -1)
            if g.tokens.isEmpty { tFirst = DispatchTime.now().uptimeNanoseconds; g.firstTokenMs = Double(tFirst - t0) / 1e6 }
            if stopAtEOG, owner.isEOG(t) { break }
            g.tokens.append(t)
            if g.tokens.count >= maxTokens { break }
            batch.n_tokens = 1
            batch.token[0] = t
            batch.pos[0] = Int32(at)
            batch.n_seq_id[0] = 1
            batch.seq_id[0]![0] = seq
            batch.logits[0] = 1
            let rc = llama_decode(ctx, batch)
            llama_synchronize(ctx)
            guard rc == 0 else { throw ProbeError.decode(rc) }
            at += 1
        }
        let decMs = Double(DispatchTime.now().uptimeNanoseconds - tFirst) / 1e6
        g.decodeTokensPerSecond = (g.tokens.count > 1 && decMs > 0) ? Double(g.tokens.count - 1) / (decMs / 1000) : 0
        return g
    }
}

// MARK: - Pure helpers (sim-testable)

/// Which of the three mechanisms of 4.4 gives a build its cells, and the swap way that moves the prompt.
enum BuildMechanism: Int, Codable, CaseIterable, Sendable {
    case inPlace = 1, sharedCells = 2, secondContext = 3

    var label: String {
        switch self {
        case .inPlace: return "in-place trim of sequence 0"
        case .sharedCells: return "second sequence in shared cells"
        case .secondContext: return "second context on the same weights"
        }
    }
}

enum SwapWay: Int, Codable, CaseIterable, Sendable {
    case seqCopy = 1, stateCopy = 2, contextStateCopy = 3

    var label: String {
        switch self {
        case .seqCopy: return "llama_memory_seq_cp"
        case .stateCopy: return "llama_state_seq_get_data / set_data"
        case .contextStateCopy: return "state copy between contexts"
        }
    }
}

/// What a probe saw for each mechanism; `BuildMechanism.choose` takes the first that works (4.4).
struct MechanismFindings: Equatable, Sendable {
    /// seq_rm of the covered exchanges, the position shift and the notes insert were all accepted, and the reply equals a fresh prefill.
    var inPlaceWorks = false
    /// The side sequence took its cells in the shared buffer, a turn on sequence 0 kept its reuse, and some swap way verified.
    var sharedCellsWorks = false
    /// A second context built the prompt and the state copy into sequence 0 verified.
    var secondContextWorks = false
}

extension BuildMechanism {
    static func choose(_ f: MechanismFindings) -> BuildMechanism? {
        if f.inPlaceWorks { return .inPlace }
        if f.sharedCellsWorks { return .sharedCells }
        if f.secondContextWorks { return .secondContext }
        return nil
    }
}

extension SwapWay {
    /// The swap ways that verified, in the order of 4.4; the first one that works, nil if none.
    static func choose(verified: [SwapWay]) -> SwapWay? { verified.sorted { $0.rawValue < $1.rawValue }.first }
}

/// The prewarm boundary by the two-render method (4.4): render the next prompt with two different user texts through the same
/// function a real turn uses; the text before the first difference is what a prewarm can already have read. When the last
/// prefix token fuses with the first user character the safe boundary is one token earlier.
enum PrewarmBoundary {
    struct Result: Equatable {
        let prefixText: String
        /// Tokens of the two full renders that are equal from the start.
        let commonTokens: Int
        /// Tokens of the shared text on its own.
        let prefixTokens: Int
        var boundaryTokens: Int { min(commonTokens, prefixTokens) }
        /// The shared text ends on a token boundary of both full renders.
        var exact: Bool { commonTokens >= prefixTokens }
    }

    static func commonPrefix(_ a: String, _ b: String) -> String {
        var out = String.UnicodeScalarView()
        var ia = a.unicodeScalars.makeIterator(), ib = b.unicodeScalars.makeIterator()
        while let x = ia.next(), let y = ib.next(), x == y { out.append(x) }
        return String(out)
    }

    static func commonPrefix<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        var n = 0
        while n < a.count, n < b.count, a[n] == b[n] { n += 1 }
        return n
    }

    /// `renderA` / `renderB`: the same prompt with two user texts that differ from their first character.
    static func analyze(renderA: String, renderB: String, tokenize: (String) -> [Int32]) -> Result {
        let prefix = commonPrefix(renderA, renderB)
        return Result(prefixText: prefix, commonTokens: commonPrefix(tokenize(renderA), tokenize(renderB)), prefixTokens: tokenize(prefix).count)
    }

    /// The two user texts every boundary probe uses: different first characters, no shared words.
    static let userTextA = "Alpha question about the weather in the mountains tomorrow."
    static let userTextB = "Zulu: what are you doing?"
}

/// The trigger of 4.4 over measured quantities: a compaction step is due when `free < B + 2·k·e`, with `k` the smallest integer
/// with `k ≥ (B + k·e) / (v·b)`. `B` is the build: the system block, the fixed blocks, the notes of the covered exchanges and
/// the uncovered tail (the newest two exchanges).
enum BuildTrigger {
    struct Result: Equatable {
        /// Tokens of raw history in the window when the step first falls due.
        var depth: Int
        /// The build size at that depth.
        var buildTokens: Int
        var k: Int
        var coveredExchanges: Int
    }

    /// `k = ⌈B / (v·b − e)⌉`; nil when the breaks give less reading than the conversation adds (`v·b ≤ e`).
    static func k(build: Int, exchange e: Int, readPerBreak vb: Double) -> Int? {
        CompactionStep.k(build: build, exchange: Double(e), readPerBreak: vb)
    }

    /// Walks the window one exchange at a time and returns the first depth at which the step is due. `window` is `H` of 4.1 with
    /// everything but the raw history already taken out; `fixed` is what the build carries besides the system block and the notes
    /// (tools, the turn's own tokens, the memory block as it is). nil when the window fills before a step falls due.
    static func due(window H: Int, system: Int, fixed: Int, exchange e: Int, note: Int, readPerBreak vb: Double) -> Result? {
        guard e > 0, H > 0 else { return nil }
        var x = 1
        while x * e <= H {
            let covered = max(0, x - 2)
            let B = system + fixed + covered * note + 2 * e
            let free = H - x * e
            let need = k(build: B, exchange: e, readPerBreak: vb).map { B + 2 * $0 * e } ?? B
            if free < need { return Result(depth: x * e, buildTokens: B, k: k(build: B, exchange: e, readPerBreak: vb) ?? 0, coveredExchanges: covered) }
            x += 1
        }
        return nil
    }
}

enum ProbeStats {
    /// Nearest-rank percentile (0 for an empty list).
    static func percentile(_ v: [Double], _ p: Double) -> Double {
        let s = v.sorted()
        guard !s.isEmpty else { return 0 }
        return s[min(s.count - 1, max(0, Int((Double(s.count) * p).rounded(.up)) - 1))]
    }

    static func summary(_ v: [Double]) -> [String: Any] {
        guard !v.isEmpty else { return ["n": 0] }
        func r(_ x: Double) -> Double { (x * 10).rounded() / 10 }
        return ["n": v.count, "min": r(v.min()!), "p50": r(percentile(v, 0.5)), "p95": r(percentile(v, 0.95)), "max": r(v.max()!),
                "mean": r(v.reduce(0, +) / Double(v.count))]
    }

    /// Length of the common prefix of two token lists.
    static func commonTokens(_ a: [Int32], _ b: [Int32]) -> Int { PrewarmBoundary.commonPrefix(a, b) }
}

/// The calibration file `Volocal/Resources/context-calibration.json`: what C01 proved per model, read by C02 (which mechanism and
/// swap way to build) and C03/Q01 (the baseline first-word delay). Merged from the per-model evidence by `scripts/c01-calibration.py`.
struct ContextCalibration: Codable, Equatable, Sendable {
    struct Baseline: Codable, Equatable, Sendable {
        var nCtx: Int
        var readTokensPerSecond: Double?
        var firstTokenMs: Double?
        var firstAudioMs: Double?
        var stopLatencyMs: Double?
        var footprintMB: Double?
    }

    struct Model: Codable, Equatable, Sendable {
        var arch: String
        /// Partial `seq_rm` of the covered exchanges, the position shift and the notes insert were accepted and left the positions as a fresh prompt has them.
        var trimAccepted: Bool?
        /// `seq_rm` back to the end of the system block accepted.
        var systemTrimAccepted: Bool?
        /// What mechanism 1 was chosen on besides acceptance: whether the reply after the in-place change equalled a fresh prefill,
        /// and how many of its greedy tokens agreed.
        var inPlaceReplyIdentical: Bool?
        var inPlaceCommonTokens: Int?
        var mechanism: Int?
        var swapWay: Int?
        var prewarmBoundaryExact: Bool?
        var prewarmGainMs: Double?
        var baseline: Baseline?
        /// The same turns at the one user-override size (measured for one model).
        var baselineOverride: Baseline?
        /// `c` (4.3): the largest source, in tokens, a note of this model passed the checks with, measured by C04's planted-fact run. Absent: the model
        /// starts at one exchange and learns it (`NoteChunkSize`).
        var noteChunkTokens: Int?
    }

    var version = 1
    var models: [String: Model] = [:]

    /// `other` replaces this file's entry for `name`; a baseline it does not carry keeps the old one.
    mutating func merge(model name: String, _ other: Model) {
        var m = other
        if m.baseline == nil { m.baseline = models[name]?.baseline }
        if m.baselineOverride == nil { m.baselineOverride = models[name]?.baselineOverride }
        models[name] = m
    }

    static func decode(_ data: Data) throws -> ContextCalibration { try JSONDecoder().decode(ContextCalibration.self, from: data) }

    func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }
}

// MARK: - Calibration, read at load (C02)

extension ContextCalibration {
    /// The bundled file, read once. A missing or malformed file reads as empty: no model has a proven mechanism then, and nothing is built.
    static let bundled: ContextCalibration = {
        final class Token {}
        guard let url = Bundle(for: Token.self).url(forResource: "context-calibration", withExtension: "json"),
              let data = try? Data(contentsOf: url), let c = try? decode(data) else { return ContextCalibration() }
        return c
    }()

    /// The catalog key of C01's scripts for a model file (`<model>-<quant>`, lower case); nil for a file the catalog does not know.
    static func key(forFile file: String) -> String? {
        ModelCatalog.bundled.entry(filename: file).map { "\($0.model)-\($0.quant)".lowercased() }
    }

    func model(forFile file: String) -> Model? { Self.key(forFile: file).flatMap { models[$0] } }
}

extension ContextCalibration.Model {
    /// What C01 proved: the mechanism that gives a build its cells and how the build moves to sequence 0. nil mechanism: nothing proven
    /// for this model, so no build is made (the prewarm needs no mechanism).
    var buildMechanism: BuildMechanism? { mechanism.flatMap(BuildMechanism.init(rawValue:)) }
    var swapWayProven: SwapWay { swapWay.flatMap(SwapWay.init(rawValue:)) ?? .seqCopy }
}
