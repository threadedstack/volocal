import Foundation

private let logger = VLog.logger("catalog")

/// D01: recommended sampling shipped with a catalog entry (a subset of `SamplingParams`).
struct CatalogSampling: Codable, Equatable, Sendable {
    var temperature: Double
    var topK: Int
    var topP: Double
    var minP: Double

    /// Overlays these values on `base`, leaving reply caps, penalties and stops untouched.
    func applied(to base: SamplingParams) -> SamplingParams {
        var s = base
        s.temperature = temperature; s.topK = topK; s.topP = topP; s.minP = minP
        return s
    }
}

/// V01: the vision projector (`mmproj` GGUF) a catalog model is paired with. It lives next to the model (`hf/<repo>/<file>`);
/// `sizeBytes` and `sha256` come from the HF tree (LFS oid) by `scripts/build-catalog.py`.
struct ProjectorRef: Codable, Equatable, Sendable {
    var hfRepo: String
    var hfFilename: String
    var sizeBytes: Int64
    var sha256: String

    var id: String { "\(hfRepo)/\(hfFilename)" }
    var relativePath: String { "hf/\(hfRepo)/\(hfFilename)" }
    var spec: DownloadSpec { DownloadSpec(repo: hfRepo, file: hfFilename, size: sizeBytes, sha256: sha256, url: nil) }
}

struct CatalogEntry: Codable, Equatable, Identifiable, Sendable {
    var model: String
    var displayName: String
    var quant: String
    var hfRepo: String
    var hfFilename: String
    var params: Int64
    var sizeBytes: Int64
    var sha256: String?
    var minRamGB: Double
    var thinking: Bool
    var chatTemplateHint: String
    var recommendedSampling: CatalogSampling?
    var tags: [String]
    /// Architecture facts for the D05 memory estimator, read from the GGUF header by `scripts/build-catalog.py`.
    var geometry: ModelGeometry? = nil
    /// `phys_footprint` growth around the whole LLM load (default n_ctx/n_ubatch, f16 KV) measured on the iPhone 13 Pro Max
    /// (`est_probe`, `[mem] est= actual=`); the D05 estimator is anchored on it (weights are mmap'd and excluded).
    var measuredLoadMB: Double? = nil
    /// V01: projector that lets this model see (nil = text-only).
    var mmproj: ProjectorRef? = nil
    /// Where the file downloads from when it is not on Hugging Face.
    var download: URL? = nil

    var id: String { "\(hfRepo)/\(hfFilename)" }
    var downloadURL: URL { download ?? URL(string: "https://huggingface.co/\(hfRepo)/resolve/main/\(hfFilename)")! }
}

enum CatalogFitVerdict: String, Sendable { case fits, tight, over }

/// Memory-fit estimate for a catalog entry (D05 `MemoryEstimator`: weights + KV + graph reserve for the entry's geometry).
struct CatalogFit: Equatable, Sendable {
    let needBytes: UInt64
    let ceilingBytes: UInt64
    let verdict: CatalogFitVerdict
    var othersBytes: UInt64 = 0
    var estimate: MemoryEstimate? = nil

    /// Projected footprint over the ceiling (what the fit classes are defined on).
    var ratio: Double { ceilingBytes > 0 ? Double(needBytes + othersBytes) / Double(ceilingBytes) : .infinity }
    var json: [String: Any] {
        var j: [String: Any] = ["verdict": verdict.rawValue, "needBytes": needBytes, "ceilingBytes": ceilingBytes,
                                "othersBytes": othersBytes, "ratio": (ratio * 1000).rounded() / 1000,
                                "source": estimate?.source ?? "coarse"]
        if let e = estimate { j["estimate"] = e.json }
        return j
    }
}

struct ModelCatalog: Sendable {
    let entries: [CatalogEntry]
    let defaultID: String

    static let gib: Double = 1_073_741_824

    static let onlineRulesURL = URL(string: "https://cdn.jsdelivr.net/gh/a-ghorbani/pocketpal-device-rules@main/rules.ios.json")!
    static let refreshTimeout: TimeInterval = 10

    var defaultEntry: CatalogEntry { entries.first { $0.id == defaultID } ?? entries[0] }

    func entry(id: String) -> CatalogEntry? { entries.first { $0.id == id } }
    func entry(filename: String) -> CatalogEntry? { entries.first { $0.hfFilename == filename } }

    // MARK: Loading

    private final class BundleToken {}

    /// The bundled catalog (`model-catalog.json`). Throws if the resource is missing or malformed.
    static func loadBundled(bundle: Bundle = Bundle(for: BundleToken.self)) throws -> ModelCatalog {
        guard let url = bundle.url(forResource: "model-catalog", withExtension: "json") else { throw CatalogError.missingResource }
        return try decode(try Data(contentsOf: url))
    }

    private struct Document: Codable { var version: Int; var defaultID: String; var entries: [CatalogEntry] }

    static func decode(_ data: Data) throws -> ModelCatalog {
        let doc = try JSONDecoder().decode(Document.self, from: data)
        guard !doc.entries.isEmpty else { throw CatalogError.invalid("no entries") }
        var seen = Set<String>()
        for e in doc.entries {
            try validate(e)
            guard seen.insert(e.id).inserted else { throw CatalogError.invalid("duplicate id \(e.id)") }
        }
        guard seen.contains(doc.defaultID) else { throw CatalogError.invalid("defaultID \(doc.defaultID) not in entries") }
        return ModelCatalog(entries: doc.entries, defaultID: doc.defaultID)
    }

    /// Bundled catalog, loaded once. The default entry also backs `ModelRegistry`.
    static let bundled: ModelCatalog = {
        do { return try loadBundled() } catch {
            logger.error("[catalog] bundled load failed: \(String(describing: error))")
            // Last-resort constant so the app still boots with the default model.
            return ModelCatalog(entries: [fallbackEntry], defaultID: fallbackEntry.id)
        }
    }()

    static let fallbackEntry = CatalogEntry(
        model: "volocal-v5", displayName: "Volocal v5", quant: "Q4_K_S", hfRepo: "threadedstack/volocal",
        hfFilename: "volocal-v5-Q4_K_S.gguf", params: 1_881_825_088, sizeBytes: 1_080_942_208,
        sha256: "6bd9e236caeb7b7244accd440f5a5a644d2a5fe796f8f61443f36241b4820679",
        minRamGB: 2.4, thinking: true, chatTemplateHint: "qwen3", recommendedSampling: nil, tags: ["default"],
        mmproj: ProjectorRef(hfRepo: "bartowski/Qwen_Qwen3.5-2B-GGUF", hfFilename: "mmproj-Qwen_Qwen3.5-2B-f16.gguf", sizeBytes: 668_227_136,
                             sha256: "044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36"),
        download: URL(string: "https://github.com/threadedstack/volocal/releases/download/volocal-v5/volocal-v5-Q4_K_S.gguf")!)

    /// Entry fields become URL path segments and a local filename, so reject anything that could escape them.
    static func validate(_ e: CatalogEntry) throws {
        let seg = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._-]*$")
        func ok(_ s: String) -> Bool { seg.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil && !s.contains("..") }
        let parts = e.hfRepo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy(ok) else { throw CatalogError.invalid("bad repo \(e.hfRepo)") }
        guard ok(e.hfFilename), e.hfFilename.lowercased().hasSuffix(".gguf") else { throw CatalogError.invalid("bad filename \(e.hfFilename)") }
        guard e.sizeBytes > 0 else { throw CatalogError.invalid("size \(e.id)") }
        if let h = e.sha256, h.count != 64 || h.contains(where: { !$0.isHexDigit }) { throw CatalogError.invalid("sha256 \(e.id)") }
        if let m = e.mmproj {
            let mp = m.hfRepo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard mp.count == 2, mp.allSatisfy(ok), ok(m.hfFilename), HFParse.isMMProj(m.hfFilename), m.hfFilename.lowercased().hasSuffix(".gguf"),
                  m.sizeBytes > 0, m.sha256.count == 64, m.sha256.allSatisfy(\.isHexDigit) else { throw CatalogError.invalid("mmproj \(e.id)") }
        }
    }

    // MARK: Fit and recommendation

    static func estimate(_ e: CatalogEntry, params: ContextInitParams = ContextInitParams(), withVision: Bool = false) -> MemoryEstimate {
        let est = MemoryEstimator.estimate(geometry: e.geometry, weightsBytes: UInt64(e.sizeBytes), params: params, anchorMB: e.measuredLoadMB,
                                           metalCold: !MetalRuntime.isWarm)
        guard withVision, let m = e.mmproj else { return est }
        return est.withVision(projectorBytes: UInt64(m.sizeBytes))
    }

    /// `withVision`: the entry's projector and the encoder buffer count too (V01; the projector is loaded only while the camera is on).
    static func needBytes(_ e: CatalogEntry, params: ContextInitParams = ContextInitParams(), withVision: Bool = false) -> UInt64 {
        estimate(e, params: params, withVision: withVision).totalBytes
    }

    /// `others` = resident footprint that is not the LLM (app + STT + TTS); 0 when unknown.
    static func fit(_ e: CatalogEntry, ceilingBytes: UInt64, othersBytes: UInt64 = 0, params: ContextInitParams = ContextInitParams(),
                    withVision: Bool = false) -> CatalogFit {
        let est = estimate(e, params: params, withVision: withVision)
        let verdict: CatalogFitVerdict
        switch ModelFit.classify(projectedBytes: est.totalBytes + othersBytes, ceilingBytes: ceilingBytes) {
        case .fits: verdict = .fits
        case .tight: verdict = .tight
        case .wontFit: verdict = .over
        }
        return CatalogFit(needBytes: est.totalBytes, ceilingBytes: ceilingBytes, verdict: verdict, othersBytes: othersBytes, estimate: est)
    }

    /// Entries whose declared RAM requirement the tier allows.
    func entries(for tier: DeviceTier) -> [CatalogEntry] { entries.filter { $0.minRamGB <= tier.maxModelMinRamGB } }

    /// Tier-eligible entries that also fit the measured ceiling (`need <= 0.85 * ceiling`), default first, then comfortable
    /// fits before tight ones, smaller before larger.
    func recommended(tier: DeviceTier, ceilingBytes: UInt64, othersBytes: UInt64 = 0) -> [(entry: CatalogEntry, fit: CatalogFit)] {
        entries(for: tier)
            .map { ($0, Self.fit($0, ceilingBytes: ceilingBytes, othersBytes: othersBytes)) }
            .filter { $0.1.verdict != .over }
            .sorted { a, b in
                let ad = a.0.id == defaultID, bd = b.0.id == defaultID
                if ad != bd { return ad }
                if a.1.verdict != b.1.verdict { return a.1.verdict == .fits }
                return a.0.sizeBytes < b.0.sizeBytes
            }
            .map { (entry: $0.0, fit: $0.1) }
    }

    // MARK: Optional online refresh (PocketPal device-rules)

    /// Parses PocketPal's `rules.<platform>.json` into entries for one tier. Malformed or unsafe candidates are skipped.
    static func entries(fromRules data: Data, tier: DeviceTier) -> [CatalogEntry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tiers = root["tiers"] as? [String: Any],
              let candidates = (tiers[tier.rawValue] as? [String: Any])?["candidates"] as? [[String: Any]] else { return [] }
        return candidates.compactMap { c -> CatalogEntry? in
            guard let model = c["model"] as? String, let repo = c["hf_repo"] as? String, let file = c["hf_filename"] as? String,
                  let size = (c["size_bytes"] as? NSNumber)?.int64Value, !file.lowercased().contains("mmproj") else { return nil }
            let e = CatalogEntry(
                model: model, displayName: (c["display_name"] as? String) ?? model, quant: ((c["quant"] as? String) ?? "").uppercased(),
                hfRepo: repo, hfFilename: file, params: (c["params"] as? NSNumber)?.int64Value ?? 0, sizeBytes: size,
                sha256: c["sha256"] as? String, minRamGB: (c["min_ram_gb"] as? NSNumber)?.doubleValue ?? 0,
                thinking: model.lowercased().hasPrefix("qwen3"), chatTemplateHint: "", recommendedSampling: nil, tags: ["online"])
            return (try? validate(e)) != nil ? e : nil
        }
    }

    /// Bundled entries plus online ones; an online entry with the same id replaces the bundled one's size/hash, never the curated fields.
    func merging(online: [CatalogEntry]) -> ModelCatalog {
        var out = entries
        for o in online {
            if let i = out.firstIndex(where: { $0.id == o.id }) {
                out[i].sizeBytes = o.sizeBytes
                if o.sha256 != nil { out[i].sha256 = o.sha256 }
            } else {
                out.append(o)
            }
        }
        return ModelCatalog(entries: out, defaultID: defaultID)
    }

    typealias Fetcher = @Sendable (URL, TimeInterval) async throws -> Data

    static let urlSessionFetcher: Fetcher = { url, timeout in
        try NetworkGate.allow(.download)
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue("Volocal/1.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw CatalogError.invalid("HTTP status") }
        return data
    }

    /// Opt-in refresh. Never throws: any failure (offline, timeout, bad JSON) returns the bundled catalog unchanged.
    func refreshed(tier: DeviceTier, fetch: @escaping Fetcher = ModelCatalog.urlSessionFetcher,
                   url: URL = ModelCatalog.onlineRulesURL, timeout: TimeInterval = ModelCatalog.refreshTimeout) async -> ModelCatalog {
        do {
            let data = try await withTimeout(timeout) { try await fetch(url, timeout) }
            let online = Self.entries(fromRules: data, tier: tier)
            logger.info("[catalog] refresh ok online=\(online.count)")
            return merging(online: online)
        } catch {
            logger.info("[catalog] refresh failed, using bundled: \(String(describing: error))")
            return self
        }
    }

    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await op() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw CatalogError.timeout }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Catalog the app should use: refreshed when the toggle is on, otherwise bundled (no network, ever).
    static func resolve(refreshEnabled: Bool, tier: DeviceTier, fetch: @escaping Fetcher = ModelCatalog.urlSessionFetcher) async -> ModelCatalog {
        refreshEnabled ? await bundled.refreshed(tier: tier, fetch: fetch) : bundled
    }
}

enum CatalogError: Error, Equatable { case missingResource, invalid(String), timeout }
