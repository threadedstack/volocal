import Foundation

private let logger = VLog.logger("gguf")

/// Everything the app needs to know about a GGUF without loading its weights (A04b).
struct GGUFMetadata: Codable, Equatable, Sendable {
    var name: String?
    var arch: String
    var nParams: UInt64
    var sizeBytes: UInt64
    var nCtxTrain: Int
    var chatTemplate: String?
    var bosToken: String?
    var eosToken: String?
    /// Sampling the model's authors recommend (`general.sampling.*`), seeds A05 defaults.
    var recommendedSampling: [String: Double]
    var tensorCount: UInt64
    var version: UInt32

    var paramsLabel: String {
        let b = Double(nParams) / 1e9
        return b >= 0.95 ? String(format: "%.1fB", b) : String(format: "%.0fM", Double(nParams) / 1e6)
    }

    static let samplingKeys = [
        "general.sampling.temp", "general.sampling.top_k", "general.sampling.top_p", "general.sampling.min_p",
        "general.sampling.penalty_repeat", "general.sampling.penalty_last_n", "general.sampling.typical_p",
        "general.sampling.mirostat", "general.sampling.mirostat_tau", "general.sampling.mirostat_eta",
    ]

    /// Validates the file (`GGUFValidator`), then reads metadata with a `vocab_only` llama load inside the
    /// untrusted-file sentinel. Never loads weights. Prefer `GGUFInfoStore.metadata` (cached).
    static func read(path: String, enforceSentinel: Bool = true) throws -> GGUFMetadata {
        let header = try GGUFValidator.validate(path: path)
        let raw = try ModelSentinel.shared.guarded(op: "reading-meta", path: path, enforce: enforceSentinel) {
            try LlamaContext.readModelMeta(path: path, extraKeys: samplingKeys + ["\(header.architecture).context_length"])
        }
        var sampling: [String: Double] = [:]
        for (k, v) in raw.meta where k.hasPrefix("general.sampling.") {
            if let d = Double(v) { sampling[String(k.dropFirst("general.sampling.".count))] = d }
        }
        // `vocab_only` loads may leave n_ctx_train at 0 for newer architectures: fall back to the raw key.
        let nCtxTrain = raw.nCtxTrain > 0 ? raw.nCtxTrain : (raw.meta["\(header.architecture).context_length"].flatMap { Int($0) } ?? 0)
        let m = GGUFMetadata(
            name: raw.name ?? header.name, arch: header.architecture, nParams: raw.nParams, sizeBytes: header.fileSize,
            nCtxTrain: nCtxTrain, chatTemplate: raw.chatTemplate, bosToken: raw.bosToken, eosToken: raw.eosToken,
            recommendedSampling: sampling, tensorCount: header.tensorCount, version: header.version)
        logger.info("[gguf] arch=\(m.arch) params=\(m.paramsLabel) nctx_train=\(m.nCtxTrain) template=\(m.chatTemplate == nil ? "absent" : "present") bos=\(m.bosToken ?? "-") eos=\(m.eosToken ?? "-") sampling=\(sampling.count)")
        return m
    }
}

/// Persisted verdict of the control-token check (R3-22) for one template on one model.
struct TemplateVerdict: Codable, Equatable, Sendable {
    var templateID: String
    var source: String
    var ok: Bool
    var markers: [String: Int]
    var mismatched: [String]
    /// Plain-text delimiters accepted as multi-token text because the model's own template uses them (G1 #11).
    var textDelimiters: [String]? = nil
}

/// Metadata cache: read ONCE at import/download completion (here: first use) and never re-read at launch
/// (R2). Keyed by path + size + mtime so a replaced file is re-read. Also holds template verdicts.
final class GGUFInfoStore: @unchecked Sendable {
    static let shared = GGUFInfoStore(file: ModelSentinel.defaultDirectory.appendingPathComponent("gguf-meta.json"))

    private struct Entry: Codable { var key: String; var meta: GGUFMetadata; var verdicts: [String: TemplateVerdict] = [:] }
    private let lock = NSLock()
    private let file: URL
    private var entries: [String: Entry]
    private(set) var readCount = 0

    init(file: URL) {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.file = file
        entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
    }

    /// The container path changes on reinstall/update, so models under `models/` are keyed by their
    /// container-relative path.
    static func key(_ path: String) -> String {
        if let r = path.range(of: "/models/", options: .backwards) { return String(path[r.lowerBound...].dropFirst()) }
        return path
    }

    private static func fingerprint(_ path: String) throws -> String {
        let a = try FileManager.default.attributesOfItem(atPath: path)
        let size = (a[.size] as? UInt64) ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v2|\(size)|\(Int(mtime))"
    }

    /// Cached metadata for `path`; reads (validate + sentinel + vocab_only load) only on a miss.
    func metadata(path rawPath: String, trusted: Bool = false) throws -> GGUFMetadata {
        let path = rawPath
        let fp: String
        do { fp = try Self.fingerprint(path) } catch { throw GGUFError.unreadable(error.localizedDescription) }
        lock.lock()
        if let e = entries[Self.key(path)], e.key == fp { lock.unlock(); return e.meta }
        lock.unlock()
        guard trusted || !ModelSentinel.shared.isBad(path) else { throw GGUFError.knownBad((path as NSString).lastPathComponent) }
        let meta = try GGUFMetadata.read(path: path, enforceSentinel: !trusted)
        lock.lock()
        entries[Self.key(path)] = Entry(key: fp, meta: meta)
        readCount += 1
        persist()
        lock.unlock()
        return meta
    }

    func isCached(path: String) -> Bool {
        guard let fp = try? Self.fingerprint(path) else { return false }
        lock.lock(); defer { lock.unlock() }
        return entries[Self.key(path)]?.key == fp
    }

    func verdict(path: String, templateID: String) -> TemplateVerdict? {
        lock.lock(); defer { lock.unlock() }
        return entries[Self.key(path)]?.verdicts[templateID]
    }

    func saveVerdict(_ v: TemplateVerdict, path: String) {
        lock.lock(); defer { lock.unlock() }
        entries[Self.key(path)]?.verdicts[v.templateID] = v
        persist()
    }

    func forget(path: String) {
        lock.lock(); defer { lock.unlock() }
        entries[Self.key(path)] = nil
        persist()
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: file, options: [.atomic]) }
    }
}
