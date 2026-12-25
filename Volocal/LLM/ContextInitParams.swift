import Foundation

enum KVCacheType: String, Codable, Sendable, CaseIterable {
    case f16, q8_0, q4_0
    var isQuantized: Bool { self != .f16 }
}

enum FlashAttnMode: String, Codable, Sendable, CaseIterable {
    case auto, enabled, disabled
}

/// Context-creation parameters (A05). Persisted per model (A06 `ctxByModelID`); `nil` means "pick for this
/// model/device" (n_ubatch from the vocabulary size, threads from the offload state).
struct ContextInitParams: Codable, Equatable, Sendable {
    /// The user's context size for this model; 0 = automatic (`ContextSizing`: the trained length or what fits in memory,
    /// whichever is smaller, computed once at load). Any value up to the model's trained length is allowed.
    var nCtx = 0
    var nBatch = 512
    /// R2: an explicit memory lever (the worst-case graph reserve holds an `n_ubatch x n_vocab x 4 B` logit
    /// tensor). nil = `defaultNUBatch(vocabSize:)`.
    var nUBatch: Int?
    var nThreads: Int?
    var nThreadsBatch: Int?
    var nGpuLayers = 99
    var cacheTypeK: KVCacheType = .f16
    var cacheTypeV: KVCacheType = .f16
    var flashAttn: FlashAttnMode = .auto
    var useMmap = true
    /// C01: sequences the context holds (the conversation, plus a side sequence for background work). 1 = today.
    var nSeqMax = 1
    /// C01: one KV buffer shared by all sequences (`n_ctx` is then the total over them).
    var kvUnified = false
    /// C01: full-size cache for sliding-window models. nil = llama.cpp's own default.
    var swaFull: Bool?

    init() {}

    /// Lenient: a missing or malformed field keeps its default, so adding a field never invalidates saved params.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ContextInitParams()
        nCtx = (try? c.decodeIfPresent(Int.self, forKey: .nCtx)) ?? d.nCtx
        nBatch = (try? c.decodeIfPresent(Int.self, forKey: .nBatch)) ?? d.nBatch
        nUBatch = (try? c.decodeIfPresent(Int.self, forKey: .nUBatch)) ?? nil
        nThreads = (try? c.decodeIfPresent(Int.self, forKey: .nThreads)) ?? nil
        nThreadsBatch = (try? c.decodeIfPresent(Int.self, forKey: .nThreadsBatch)) ?? nil
        nGpuLayers = (try? c.decodeIfPresent(Int.self, forKey: .nGpuLayers)) ?? d.nGpuLayers
        cacheTypeK = (try? c.decodeIfPresent(KVCacheType.self, forKey: .cacheTypeK)) ?? d.cacheTypeK
        cacheTypeV = (try? c.decodeIfPresent(KVCacheType.self, forKey: .cacheTypeV)) ?? d.cacheTypeV
        flashAttn = (try? c.decodeIfPresent(FlashAttnMode.self, forKey: .flashAttn)) ?? d.flashAttn
        useMmap = (try? c.decodeIfPresent(Bool.self, forKey: .useMmap)) ?? d.useMmap
        nSeqMax = (try? c.decodeIfPresent(Int.self, forKey: .nSeqMax)) ?? d.nSeqMax
        kvUnified = (try? c.decodeIfPresent(Bool.self, forKey: .kvUnified)) ?? d.kvUnified
        swaFull = (try? c.decodeIfPresent(Bool.self, forKey: .swaFull)) ?? nil
    }

    /// 128 for very large vocabularies (Qwen3.5 ~248k: the logit reserve is ~254 MB at 256, ~508 MB at 512), else 256.
    static func defaultNUBatch(vocabSize: Int) -> Int { vocabSize > 150_000 ? 128 : 256 }

    /// Architectures whose KV cache is small (hybrid/recurrent): quantizing it saves too little to be worth it.
    static let hybridArchitectures: Set<String> = [
        "qwen35", "qwen3next", "lfm2", "lfm2moe", "mamba", "mamba2", "rwkv6", "rwkv7", "jamba", "granitehybrid",
        "falcon-h1", "nemotron_h",
    ]

    /// Minimum measured saving for a quantized KV cache to be used at all (R2).
    static let minKVSavingMB = 30.0

    /// A quantized KV cache is only ever applied when the architecture is not hybrid AND the measured saving
    /// (f16 resident minus quantized resident, `measuredResidentMB`) is at least `minKVSavingMB`.
    static func shouldQuantizeKV(arch: String, measuredSavingMB: Double) -> Bool {
        !hybridArchitectures.contains(arch) && measuredSavingMB >= minKVSavingMB
    }

    /// Legal values: n_ctx in 256...32768, n_batch >= n_ubatch >= 1, quantized KV forces flash attention on
    /// (a quantized V cache requires it; `auto` can switch it off per backend and make context creation fail).
    func normalized() -> ContextInitParams {
        var p = self
        p.nCtx = nCtx <= 0 ? 0 : Swift.max(256, nCtx)
        p.nBatch = Swift.min(4096, Swift.max(32, nBatch))
        if let u = nUBatch { p.nUBatch = Swift.min(Swift.max(1, u), p.nBatch) }
        p.nGpuLayers = Swift.max(0, nGpuLayers)
        p.nSeqMax = Swift.max(1, nSeqMax)
        if let t = nThreads { p.nThreads = Swift.min(16, Swift.max(1, t)) }
        if let t = nThreadsBatch { p.nThreadsBatch = Swift.min(16, Swift.max(1, t)) }
        if p.cacheTypeK.isQuantized || p.cacheTypeV.isQuantized { p.flashAttn = .enabled }
        return p
    }

    /// n_ubatch actually used for a model with `vocabSize` tokens.
    func resolvedNUBatch(vocabSize: Int) -> Int {
        Swift.min(nUBatch ?? Self.defaultNUBatch(vocabSize: vocabSize), nBatch)
    }

    /// 2 threads / 2 batch threads when every layer is on the GPU (CPU only feeds Metal), else cores - 2.
    func resolvedThreads(cores: Int = ProcessInfo.processInfo.processorCount) -> (gen: Int, batch: Int) {
        #if targetEnvironment(simulator)
        let offloaded = false   // the simulator context runs with n_gpu_layers = 0
        #else
        let offloaded = nGpuLayers >= 99
        #endif
        let auto = offloaded ? 2 : Swift.max(1, Swift.min(8, cores - 2))
        return (nThreads ?? auto, nThreadsBatch ?? auto)
    }

    /// The params with KV quantization removed (fallback of the context-create retry and the hybrid-arch rule).
    func withF16KV() -> ContextInitParams {
        var p = self
        p.cacheTypeK = .f16
        p.cacheTypeV = .f16
        p.flashAttn = .auto
        return p
    }

    var json: [String: Any] {
        ["nCtx": nCtx, "nBatch": nBatch, "nUBatch": nUBatch ?? NSNull(), "nThreads": nThreads ?? NSNull(),
         "nThreadsBatch": nThreadsBatch ?? NSNull(), "nGpuLayers": nGpuLayers, "cacheTypeK": cacheTypeK.rawValue,
         "cacheTypeV": cacheTypeV.rawValue, "flashAttn": flashAttn.rawValue, "useMmap": useMmap,
         "nSeqMax": nSeqMax, "kvUnified": kvUnified, "swaFull": swaFull ?? NSNull()]
    }

    func applying(_ json: [String: Any], normalize: Bool = true) throws -> ContextInitParams {
        var p = self
        func int(_ k: String, _ v: Any) throws -> Int {
            guard let n = (v as? NSNumber)?.intValue else { throw SamplingError.badValue(k) }
            return n
        }
        func str<T: RawRepresentable>(_ k: String, _ v: Any, _ t: T.Type) throws -> T where T.RawValue == String {
            guard let s = v as? String, let r = T(rawValue: s) else { throw SamplingError.badValue(k) }
            return r
        }
        for (k, v) in json {
            switch k {
            case "nCtx": p.nCtx = try int(k, v)
            case "nBatch": p.nBatch = try int(k, v)
            case "nUBatch": p.nUBatch = v is NSNull ? nil : try int(k, v)
            case "nThreads": p.nThreads = v is NSNull ? nil : try int(k, v)
            case "nThreadsBatch": p.nThreadsBatch = v is NSNull ? nil : try int(k, v)
            case "nGpuLayers": p.nGpuLayers = try int(k, v)
            case "cacheTypeK": p.cacheTypeK = try str(k, v, KVCacheType.self)
            case "cacheTypeV": p.cacheTypeV = try str(k, v, KVCacheType.self)
            case "flashAttn": p.flashAttn = try str(k, v, FlashAttnMode.self)
            case "useMmap": p.useMmap = (v as? Bool) ?? true
            case "nSeqMax": p.nSeqMax = try int(k, v)
            case "kvUnified": p.kvUnified = (v as? Bool) ?? false
            case "swaFull": p.swaFull = v is NSNull ? nil : (v as? Bool)
            default: throw SamplingError.unknownKey(k)
            }
        }
        return normalize ? p.normalized() : p
    }
}

/// `phys_footprint` growth across `llama_init_from_model`, recorded per (model, n_ctx, n_ubatch, KV, FA) (R2).
/// `llama_state_get_size` is the SERIALIZED state size and is never used for estimation.
final class ResidentMeasurements: @unchecked Sendable {
    static let shared = ResidentMeasurements(file: ModelSentinel.defaultDirectory.appendingPathComponent("ctx-measurements.json"))

    struct Entry: Codable, Equatable { var measuredResidentMB: Double; var at: Date }
    private let lock = NSLock()
    private let file: URL
    private var entries: [String: Entry]

    init(file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.file = file
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    static func key(model: String, nCtx: Int, nUBatch: Int, kvK: KVCacheType = .f16, kvV: KVCacheType = .f16, fa: Bool = false) -> String {
        "\(GGUFInfoStore.key(model))|ctx=\(nCtx)|ub=\(nUBatch)|k=\(kvK.rawValue)|v=\(kvV.rawValue)|fa=\(fa)"
    }

    func record(_ key: String, mb: Double) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = Entry(measuredResidentMB: mb, at: Date())
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: file, options: [.atomic]) }
    }

    func value(_ key: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.measuredResidentMB
    }

    var all: [String: Double] {
        lock.lock(); defer { lock.unlock() }
        return entries.mapValues(\.measuredResidentMB)
    }
}
