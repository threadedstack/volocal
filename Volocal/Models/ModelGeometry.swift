import Foundation

/// Architecture facts the memory estimator needs (D05). Read from the GGUF header by `GGUFValidator` (pure Swift,
/// never loads weights) and stored in `model-catalog.json` for catalog entries that are not downloaded yet
/// (`scripts/build-catalog.py` parses the same keys with the same rules).
struct ModelGeometry: Codable, Equatable, Sendable {
    var arch: String
    var nLayer: Int
    var nEmbd: Int
    /// Layers that hold a KV cache (hybrid models: only the full-attention layers).
    var attnLayers: Int
    var kvHeads: Int
    var keyLength: Int
    var valueLength: Int
    var nVocab: Int
    /// Recurrent/conv state held by the non-attention layers, f32, summed over layers.
    var recurrentBytes: Int
    /// The context length the model was trained for (`<arch>.context_length`); nil when the header does not say.
    var contextLength: Int?

    /// GGUF key suffixes (after `<arch>.`) read from the header.
    static let wantedSuffixes: Set<String> = [
        "block_count", "embedding_length", "attention.head_count", "attention.head_count_kv", "attention.key_length",
        "attention.value_length", "full_attention_interval", "ssm.state_size", "ssm.inner_size", "ssm.conv_kernel",
        "ssm.group_count", "shortconv.l_cache", "context_length",
    ]
    static let vocabKey = "tokenizer.ggml.tokens"

    /// `values` maps full GGUF keys to their numeric value(s) (scalars are one-element arrays); `tokens` is the
    /// element count of `tokenizer.ggml.tokens`.
    static func build(arch: String, values: [String: [Double]], nVocab: Int) -> ModelGeometry? {
        func v(_ s: String) -> [Double]? { values["\(arch).\(s)"] }
        guard let nLayer = v("block_count")?.first.map(Int.init), nLayer > 0,
              let nEmbd = v("embedding_length")?.first.map(Int.init), nEmbd > 0 else { return nil }
        let heads = v("attention.head_count") ?? [1]
        let kvArr = v("attention.head_count_kv") ?? heads
        var attn = nLayer
        var kvHeads = Int(kvArr.max() ?? 1)
        if kvArr.count > 1 {                                   // per-layer array: zero = no KV on that layer (lfm2)
            attn = kvArr.filter { $0 > 0 }.count
        } else if let interval = v("full_attention_interval")?.first.map(Int.init), interval > 0 {
            attn = nLayer / interval                           // qwen35 / qwen3next: every Nth layer is full attention
        }
        kvHeads = max(1, kvHeads)
        let headCount = max(1, Int(heads.max() ?? 1))
        let keyLen = v("attention.key_length")?.first.map(Int.init) ?? nEmbd / headCount
        let valLen = v("attention.value_length")?.first.map(Int.init) ?? keyLen
        let recLayers = nLayer - attn
        var rec = 0
        if recLayers > 0 {
            if let inner = v("ssm.inner_size")?.first, let st = v("ssm.state_size")?.first {
                let conv = v("ssm.conv_kernel")?.first ?? 4
                let groups = v("ssm.group_count")?.first ?? 1
                rec = Int(4 * (st * inner + (conv - 1) * (inner + 2 * groups * st))) * recLayers
            } else if let l = v("shortconv.l_cache")?.first {
                rec = Int(4 * (l - 1)) * nEmbd * recLayers
            }
        }
        return ModelGeometry(arch: arch, nLayer: nLayer, nEmbd: nEmbd, attnLayers: max(0, attn), kvHeads: kvHeads,
                             keyLength: max(1, keyLen), valueLength: max(1, valLen), nVocab: nVocab, recurrentBytes: rec,
                             contextLength: v("context_length")?.first.map(Int.init).flatMap { $0 > 0 ? $0 : nil })
    }

    /// Geometry of a downloaded GGUF (pure-Swift header walk).
    static func read(path: String) -> ModelGeometry? {
        cacheLock.lock(); if let g = cache[path] { cacheLock.unlock(); return g }; cacheLock.unlock()
        guard let g = (try? GGUFValidator.validate(path: path))?.geometry else { return nil }
        cacheLock.lock(); cache[path] = g; cacheLock.unlock()
        return g
    }
    /// A downloaded file never changes, so its header is walked once.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: ModelGeometry] = [:]
}
