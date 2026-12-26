import Foundation
import LlamaSwift

private let logger = VLog.logger("vision")

enum VisionError: LocalizedError {
    case loadFailed(String)
    case notLoaded
    case tokenizeFailed(Int32)
    case encodeFailed(Int32)
    case noImageChunk
    /// The image's pixels were released (history keeps only its size): it cannot be encoded or sent.
    case noPixels
    /// The model attends over a whole image at once (non-causal) and `n_ubatch` is smaller than an image.
    /// This build refuses the projector (it does not raise `n_ubatch`): reload the model with a larger n_ubatch.
    case ubatchTooSmall(needed: Int, have: Int)

    var errorDescription: String? {
        switch self {
        case .loadFailed(let p): return "Failed to load the vision projector \(p)"
        case .notLoaded: return "The vision projector is not loaded"
        case .tokenizeFailed(let rc): return "Image tokenization failed (rc=\(rc))"
        case .encodeFailed(let rc): return "Image encoding failed (rc=\(rc))"
        case .noImageChunk: return "Image tokenization produced no image chunk"
        case .noPixels: return "The image no longer holds its pixels"
        case .ubatchTooSmall(let n, let h): return "Projector refused: this model decodes an image in one non-causal batch of \(n) tokens but n_ubatch is \(h); reload the model with n_ubatch >= \(n)"
        }
    }
}

/// One image run through the vision encoder (spec 4H): the mtmd image chunk (a private copy), the encoder output
/// copied out of mtmd's shared buffer into this object's own floats, and the token / position spans.
/// `nPos < nTokens` on M-RoPE models (Qwen3.5): the prompt advances by `nPos`, the KV holds `nTokens` cells.
final class EncodedImage: @unchecked Sendable {
    let id: UUID
    let chunk: OpaquePointer
    let embd: [Float]
    let nTokens: Int
    let nPos: Int
    init(id: UUID, chunk: OpaquePointer, embd: [Float], nTokens: Int, nPos: Int) {
        self.id = id; self.chunk = chunk; self.embd = embd; self.nTokens = nTokens; self.nPos = nPos
    }
    deinit { mtmd_input_chunk_free(chunk) }
}

/// A prompt split into chunks by `mtmd_tokenize`: the `KVEntry` list the prefill walks and, for each image
/// entry, the mtmd image chunk to decode. Owns the mtmd chunk list.
final class PromptChunks: @unchecked Sendable {
    let entries: [KVEntry]
    let imageChunks: [Int: OpaquePointer]
    private let chunks: OpaquePointer
    fileprivate init(entries: [KVEntry], imageChunks: [Int: OpaquePointer], chunks: OpaquePointer) {
        self.entries = entries; self.imageChunks = imageChunks; self.chunks = chunks
    }
    deinit { mtmd_input_chunks_free(chunks) }
    var textTokens: Int { entries.reduce(0) { $0 + ($1.isImage ? 0 : 1) } }
    var imageTokens: Int { entries.reduce(0) { $0 + ($1.isImage ? $1.cells : 0) } }
}

/// The libmtmd context for the loaded model's projector (spec 4H, V02). Owned by `LocalLlamaProvider`, attached
/// to the `LlamaContext` actor. Tokenizing, encoding, image decode and `free()` are ACTOR-CONFINED: only the
/// `LlamaContext` actor (or its deinit) calls them, so they never interleave with a generation step and the main
/// actor never waits on them. The lock below guards only the pointer / cache bookkeeping (never held across mtmd work).
final class VisionContext: @unchecked Sendable {
    /// Encoded images kept for pre-encoding (V05) and re-use across turns. Sized from the frame size so every frame of the 10 s
    /// window (`FrameWindow.maxFrames` = 60) stays a hit: a 256 px frame is up to 64 tokens, so
    /// 60 x 66 x n_embd x 4 bytes (2048 on Qwen3.5 2B: ~32 MB; 4096: ~65 MB), plus 16 MB for on-request captures.
    static let cacheMaxCount = 128
    /// The projector's largest image (a square 512 px on-request image): `image_max_tokens`.
    static let imageMaxTokens = 256
    /// Image tokens one continuous frame may take (a square 256 px frame: 64, plus its begin/end tokens), for the byte cap.
    static let cacheFrameTokens = 64 + 2
    static func cacheMaxBytes(nEmbd: Int) -> Int {
        FrameWindow.maxFrames * cacheFrameTokens * max(nEmbd, 1) * MemoryLayout<Float>.size + 16 * 1024 * 1024
    }
    static func newCache(nEmbd: Int) -> BoundedCache<EncodedImage> {
        BoundedCache(maxCount: cacheMaxCount, maxBytes: cacheMaxBytes(nEmbd: nEmbd)) { $0.embd.count * MemoryLayout<Float>.size }
    }

    let mmprojPath: String
    let marker: String
    let useGPU: Bool
    let nThreads: Int
    /// Milliseconds the last `encodeNow` spent in clip preprocessing (tokenize); 0 when the chunk came from a prompt tokenize.
    private var tokenizeMs = 0.0
    private(set) var loadMs = 0.0
    private(set) var loadFootprintDeltaMB = 0.0
    private(set) var lastEncodeMs = 0.0
    private(set) var lastEncodeTokens = 0
    private(set) var lastEncodeFootprintDeltaMB = 0.0
    private(set) var encodeCount = 0
    /// `phys_footprint` growth across the first encode: the encoder compute buffer (V01's fit constant).
    private(set) var firstEncodeFootprintDeltaMB: Double?

    /// The `LlamaContext` actor encodes and decodes run on (set when the context attaches this one).
    weak var owner: LlamaContext?
    private let lock = NSLock()
    /// One encoder run at a time (mtmd keeps a single output buffer), whichever thread runs it: the continuous-frame encoder runs on
    /// its own queue, never on the `LlamaContext` actor, so it never waits behind a decode.
    private let encodeLock = NSLock()
    private var mtmd: OpaquePointer?
    private let nEmbd: Int
    private var cache: BoundedCache<EncodedImage>
    private var sizes: [String: (tokens: Int, pos: Int)] = [:]
    private var sizeOrder: [String] = []
    private(set) var nonCausal = false

    fileprivate func pointerForProbe() -> OpaquePointer? { pointer() }
    fileprivate func setNonCausal(_ v: Bool) { nonCausal = v }

    /// The live mtmd pointer (nil once freed). Callers are on the owning actor, which is also the only freer.
    private func pointer() -> OpaquePointer? { lock.lock(); defer { lock.unlock() }; return mtmd }

    private init(mtmd: OpaquePointer, path: String, marker: String, useGPU: Bool, nThreads: Int, nEmbd: Int) {
        self.mtmd = mtmd; self.mmprojPath = path; self.marker = marker; self.useGPU = useGPU
        self.nThreads = nThreads; self.nEmbd = nEmbd
        self.cache = VisionContext.newCache(nEmbd: nEmbd)
    }

    deinit { free() }

    var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return mtmd != nil }

    /// Loads `mmprojPath` against the text `model`. `warmup` stays off: clip.cpp's Qwen-VL warmup ignores
    /// `image_max_tokens` and sizes its graph for a 1472 px image (out of memory on a 6 GB phone).
    static func load(mmprojPath: String, model: OpaquePointer, nThreads: Int, marker: String = MediaMarker.current) throws -> VisionContext {
        let t0 = CFAbsoluteTimeGetCurrent()
        let before = MemoryBudget.footprint()
        var p = mtmd_context_params_default()
        #if targetEnvironment(simulator)
        p.use_gpu = false
        #else
        p.use_gpu = true
        #endif
        p.print_timings = false
        p.n_threads = Int32(max(1, nThreads))
        p.warmup = false
        p.image_max_tokens = Int32(VisionContext.imageMaxTokens)
        let useGPU = p.use_gpu
        let ctx: OpaquePointer? = marker.withCString { m in
            p.media_marker = m
            return mtmd_init_from_file(mmprojPath, model, p)
        }
        guard let ctx else {
            logger.error("[vision] load failed path=\((mmprojPath as NSString).lastPathComponent)")
            throw VisionError.loadFailed((mmprojPath as NSString).lastPathComponent)
        }
        guard mtmd_support_vision(ctx) else {
            mtmd_free(ctx)
            logger.error("[vision] load failed: projector has no vision input path=\((mmprojPath as NSString).lastPathComponent)")
            throw VisionError.loadFailed((mmprojPath as NSString).lastPathComponent)
        }
        let v = VisionContext(mtmd: ctx, path: mmprojPath, marker: marker, useGPU: useGPU, nThreads: nThreads,
                              nEmbd: Int(llama_model_n_embd_inp(model)))
        v.loadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let after = MemoryBudget.footprint()
        v.loadFootprintDeltaMB = after > before ? MemoryBudget.mb(after - before) : 0
        logger.info("[vision] load ms=\(String(format: "%.0f", v.loadMs)) footprint_delta_mb=\(v.loadFootprintDeltaMB) gpu=\(useGPU) mrope=\(mtmd_decode_use_mrope(ctx)) path=\((mmprojPath as NSString).lastPathComponent)")
        return v
    }

    /// Frees the mtmd context (and the cached chunks). Idempotent; waits for an encode in flight.
    func free() {
        encodeLock.lock(); defer { encodeLock.unlock() }
        lock.lock()
        let ctx = mtmd
        mtmd = nil
        cache.removeAll(); sizes = [:]
        lock.unlock()
        if let ctx { mtmd_free(ctx); logger.info("[vision] freed") }
    }

    // MARK: Tokenizing

    /// Splits `text` (with one marker per image, in order) into text and image chunks. `addSpecial` adds BOS
    /// where the vocabulary wants one. Throws when the marker count and image count differ.
    func tokenize(text: String, addSpecial: Bool, images: [VisionImage]) throws -> PromptChunks {
        guard let ctx = pointer() else { throw VisionError.notLoaded }
        return try tokenizeLocked(ctx, text: text, addSpecial: addSpecial, images: images)
    }

    private func tokenizeLocked(_ ctx: OpaquePointer, text: String, addSpecial: Bool, images: [VisionImage]) throws -> PromptChunks {
        var bitmaps: [OpaquePointer?] = []
        defer { for b in bitmaps { if let b { mtmd_bitmap_free(b) } } }
        for img in images {
            // `mtmd_bitmap_init` copies width*height*3 bytes: a pixel-less image (history keeps only the size) must never reach it.
            guard img.hasPixels else { throw VisionError.noPixels }
            let b: OpaquePointer? = img.rgb.withUnsafeBytes { raw in
                mtmd_bitmap_init(UInt32(img.width), UInt32(img.height), raw.bindMemory(to: UInt8.self).baseAddress)
            }
            guard let b else { throw VisionError.tokenizeFailed(-1) }
            img.id.uuidString.withCString { mtmd_bitmap_set_id(b, $0) }
            bitmaps.append(b)
        }
        guard let out = mtmd_input_chunks_init() else { throw VisionError.tokenizeFailed(-2) }
        let rc: Int32 = text.withCString { cs in
            var input = mtmd_input_text(text: cs, text_len: strlen(cs), add_special: addSpecial, parse_special: true)
            return bitmaps.withUnsafeMutableBufferPointer { bp in
                mtmd_tokenize(ctx, out, &input, bp.baseAddress, bp.count)
            }
        }
        guard rc == 0 else {
            mtmd_input_chunks_free(out)
            logger.error("[vision] tokenize failed rc=\(rc) images=\(images.count) markers=\(MediaMarker.count(in: text))")
            throw VisionError.tokenizeFailed(rc)
        }
        var entries: [KVEntry] = []
        var imageChunks: [Int: OpaquePointer] = [:]
        for i in 0..<mtmd_input_chunks_size(out) {
            guard let chunk = mtmd_input_chunks_get(out, i) else { continue }
            switch mtmd_input_chunk_get_type(chunk) {
            case MTMD_INPUT_CHUNK_TYPE_TEXT:
                var n = 0
                if let toks = mtmd_input_chunk_get_tokens_text(chunk, &n) {
                    for j in 0..<n { entries.append(.text(toks[j])) }
                }
            case MTMD_INPUT_CHUNK_TYPE_IMAGE:
                let id = mtmd_input_chunk_get_id(chunk).map { String(cString: $0) } ?? ""
                imageChunks[entries.count] = chunk
                entries.append(.image(id: id, tokens: Int(mtmd_input_chunk_get_n_tokens(chunk)), pos: Int(mtmd_input_chunk_get_n_pos(chunk))))
            default:
                mtmd_input_chunks_free(out)
                throw VisionError.tokenizeFailed(-3)
            }
        }
        return PromptChunks(entries: entries, imageChunks: imageChunks, chunks: out)
    }

    /// `image` itself, or for a pixel-less one (history keeps only the size) the same size and id with blank pixels: enough to price it.
    static func sizingProbe(_ image: VisionImage) -> VisionImage {
        image.hasPixels ? image : VisionImage(id: image.id, width: image.width, height: image.height,
                                              rgb: Data(count: image.width * image.height * 3), capturedAt: image.capturedAt)
    }

    /// Image tokens and positions `image` takes, without encoding it (fitting). Cached per image id.
    func measure(_ image: VisionImage) throws -> (tokens: Int, pos: Int) {
        let key = image.id.uuidString
        lock.lock()
        if let e = cache[key] { lock.unlock(); return (e.nTokens, e.nPos) }
        if let s = sizes[key] { lock.unlock(); return s }
        lock.unlock()
        guard let ctx = pointer() else { throw VisionError.notLoaded }
        // The cost depends only on the size, so an image history stripped of its pixels is measured as same-size placeholder pixels.
        let probe = Self.sizingProbe(image)
        let pc = try tokenizeLocked(ctx, text: marker, addSpecial: false, images: [probe])
        guard let (_, e) = pc.entries.enumerated().first(where: { $0.element.isImage }), case .image(_, let t, let p) = e else { throw VisionError.noImageChunk }
        lock.lock()
        sizes[key] = (t, p); sizeOrder.append(key)
        while sizeOrder.count > 128 { sizes[sizeOrder.removeFirst()] = nil }
        lock.unlock()
        return (t, p)
    }

    // MARK: Encoding

    /// Encodings held, and their embedding bytes.
    var cacheStats: (count: Int, bytes: Int) { lock.lock(); defer { lock.unlock() }; return (cache.count, cache.bytes) }

    /// The encoded image for `id` when already encoded.
    func cached(_ id: String) -> EncodedImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[id]
    }

    /// Encodes `image` (a no-op returning the cached result when it was encoded before) on a background thread: the encoder does
    /// not queue behind generation or the rolling decode on the `LlamaContext` actor, and nothing waits on it on the main thread.
    func encode(_ image: VisionImage) async throws -> EncodedImage {
        if let c = cached(image.id.uuidString) { return c }
        return try await Task.detached(priority: .userInitiated) { [self] in try encodeNow(image) }.value
    }

    /// Synchronous encode; callers hold the `LlamaContext` actor.
    func encodeNow(_ image: VisionImage) throws -> EncodedImage {
        if let c = cached(image.id.uuidString) { return c }
        encodeLock.lock(); defer { encodeLock.unlock() }   // `free()` waits on it: the context cannot go while this tokenizes
        guard let ctx = pointer() else { throw VisionError.notLoaded }
        let tTok = CFAbsoluteTimeGetCurrent()
        let pc = try tokenizeLocked(ctx, text: marker, addSpecial: false, images: [image])   // clip preprocess (resize, normalise) on the CPU
        tokenizeMs = (CFAbsoluteTimeGetCurrent() - tTok) * 1000
        guard let (idx, _) = pc.entries.enumerated().first(where: { $0.element.isImage }), let chunk = pc.imageChunks[idx] else { throw VisionError.noImageChunk }
        return try encodeChunkLocked(chunk, id: image.id.uuidString)
    }

    /// Runs the vision encoder on an image chunk and keeps the result (embeddings copied at once: mtmd reuses
    /// one output buffer for every encode).
    func encodeChunk(_ chunk: OpaquePointer, id: String) throws -> EncodedImage {
        encodeLock.lock(); defer { encodeLock.unlock() }
        tokenizeMs = 0   // the chunk came from the prompt's own tokenize
        return try encodeChunkLocked(chunk, id: id)
    }

    /// The caller holds `encodeLock`.
    private func encodeChunkLocked(_ chunk: OpaquePointer, id: String) throws -> EncodedImage {
        if let c = cached(id) { return c }
        guard let ctx = pointer() else { throw VisionError.notLoaded }
        let t0 = CFAbsoluteTimeGetCurrent()
        let before = MemoryBudget.footprint()
        guard let copy = mtmd_input_chunk_copy(chunk) else { throw VisionError.noImageChunk }
        let tEnc = CFAbsoluteTimeGetCurrent()
        let rc = mtmd_encode_chunk(ctx, copy)
        let encMs = (CFAbsoluteTimeGetCurrent() - tEnc) * 1000
        guard rc == 0, let out = mtmd_get_output_embd(ctx) else {
            mtmd_input_chunk_free(copy)
            logger.error("[vision] encode failed rc=\(rc)")
            throw VisionError.encodeFailed(rc)
        }
        let nTokens = Int(mtmd_input_chunk_get_n_tokens(copy))
        let nPos = Int(mtmd_input_chunk_get_n_pos(copy))
        let tCopy = CFAbsoluteTimeGetCurrent()
        let embd = Array(UnsafeBufferPointer(start: out, count: nTokens * nEmbd))
        let copyMs = (CFAbsoluteTimeGetCurrent() - tCopy) * 1000
        let uuid = UUID(uuidString: id) ?? UUID()
        let e = EncodedImage(id: uuid, chunk: copy, embd: embd, nTokens: nTokens, nPos: nPos)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        let after = MemoryBudget.footprint()
        let delta = after > before ? MemoryBudget.mb(after - before) : 0
        lastEncodeMs = ms; lastEncodeTokens = nTokens; lastEncodeFootprintDeltaMB = delta; encodeCount += 1
        if firstEncodeFootprintDeltaMB == nil { firstEncodeFootprintDeltaMB = delta }
        logger.info("[vision] encode ms=\(String(format: "%.0f", ms)) tokens=\(nTokens) pos=\(nPos) footprint_delta_mb=\(delta) thermal=\(ProcessInfo.processInfo.thermalState.rawValue) avail_mb=\(MemoryBudget.mb(MemoryBudget.available())) phases tok_ms=\(String(format: "%.0f", tokenizeMs)) gpu_ms=\(String(format: "%.0f", encMs)) copy_ms=\(String(format: "%.0f", copyMs)) gpu=\(useGPU) n_threads=\(nThreads) qos=\(Thread.current.qualityOfService.rawValue)")
        lock.lock()
        cache.set(id, e)
        lock.unlock()
        return e
    }

    /// Drops every cached encoding (memory warning).
    func dropCache() {
        lock.lock(); cache.removeAll(); lock.unlock()
    }

    // MARK: Decoding (callers hold the LlamaContext actor)

    var decodesWithMRoPE: Bool { pointer().map { mtmd_decode_use_mrope($0) } ?? false }

    /// Decodes `chunk` (an image chunk from `tokenize`) into `lctx` at `nPast` using the cached embeddings,
    /// encoding first when there are none. Returns the new `nPast`.
    func decodeImage(chunk: OpaquePointer, id: String, lctx: OpaquePointer, nPast: Int, nBatch: Int, seq: Int32 = 0) throws -> (newNPast: Int, encodedNow: Bool, rc: Int32) {
        let had = cached(id) != nil
        let enc = try encodeChunk(chunk, id: id)
        guard let ctx = pointer() else { throw VisionError.notLoaded }
        var newPast: llama_pos = 0
        // The helper only reads the embeddings; no copy.
        let rc = enc.embd.withUnsafeBufferPointer { b in
            mtmd_helper_decode_image_chunk(ctx, lctx, chunk, UnsafeMutablePointer(mutating: b.baseAddress), llama_pos(nPast), seq, Int32(nBatch), &newPast, nil, nil)
        }
        return (Int(newPast), !had, rc)
    }
}

extension VisionContext {
    /// Load-time guard: a model that attends over a whole image in one non-causal batch needs `n_ubatch` >= the
    /// image's tokens. Probes a request-size (512 px) image; throws `ubatchTooSmall` (the projector is refused).
    func checkUBatch(_ nUBatch: Int) throws {
        let side = VisionImageSize.request
        let probe = VisionImage(width: side, height: side, rgb: Data(repeating: 128, count: side * side * 3))
        guard let ctx = pointerForProbe() else { throw VisionError.notLoaded }
        let pc = try tokenize(text: marker, addSpecial: false, images: [probe])
        for (i, e) in pc.entries.enumerated() {
            guard case .image(_, let tokens, _) = e, let chunk = pc.imageChunks[i] else { continue }
            let nc = mtmd_decode_use_non_causal(ctx, chunk)
            setNonCausal(nc)
            if nc && tokens > nUBatch {
                logger.error("[vision] refused: non-causal image of \(tokens) tokens > n_ubatch=\(nUBatch)")
                throw VisionError.ubatchTooSmall(needed: tokens, have: nUBatch)
            }
        }
    }
}
