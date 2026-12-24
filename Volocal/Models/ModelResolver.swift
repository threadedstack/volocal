import Foundation

private let logger = VLog.logger("model")


/// How a model id (catalog id or file name) resolves.
struct ModelResolution: Equatable {
    let id: String
    let entry: CatalogEntry?
    /// Absolute path when the file is on disk and larger than a stub, else nil (not downloaded).
    let path: String?
    /// V01: size of the vision projector paired with this model (0 = none or unknown); counted only by `classify(..., withVision: true)`.
    var projectorBytes: UInt64 = 0
    var fileBytes: UInt64 {
        if let path, let a = try? FileManager.default.attributesOfItem(atPath: path), let n = a[.size] as? UInt64 { return n }
        return entry.map { UInt64($0.sizeBytes) } ?? 0
    }
}

enum ModelResolver {
    static func entry(for key: String) -> CatalogEntry? {
        let k = (key as NSString).lastPathComponent
        return ModelCatalog.bundled.entries.first {
            $0.model.caseInsensitiveCompare(key) == .orderedSame || $0.hfFilename.caseInsensitiveCompare(k) == .orderedSame
        }
    }

    /// Catalog model id or file name (or an absolute path) -> entry + on-disk path. Unknown names still resolve by
    /// file name in `Documents/models` (and its `dev/` folder) so a user-imported GGUF can be a persona's model.
    static func resolve(_ key: String) -> ModelResolution {
        let e = entry(for: key)
        let path = PersonaStore.resolveModelOnDisk(e?.hfFilename ?? key)
        return ModelResolution(id: e?.hfFilename ?? key, entry: e, path: path, projectorBytes: e?.mmproj.map { UInt64($0.sizeBytes) } ?? 0)
    }
}

/// Memory-fit verdict for a model (D05; thresholds and classifier in `MemoryEstimator.swift`).
enum ModelFit: String, Sendable {
    case fits, tight, wontFit

    /// Everything resident that is not the LLM (app, STT, TTS), since a swap unloads the old LLM first.
    @MainActor
    static func othersBytes(residentLLMBytes: UInt64) -> UInt64 {
        MemoryBudget.footprint().saturatingSub((residentLLMBytes > 0 ? (MemoryBudget.componentDeltas["llm"] ?? 0) + MemoryBudget.llmCheckpointBytes : 0) + MemoryBudget.visionBytes)
    }

    /// The context a load of `r` will use (the user's value for the model, else the automatic size), with what it was computed from.
    /// The search embedding model (context plan 4.9) gives way to the chat model: it is freed before a chat load and comes back only
    /// when it fits beside the new model, so it never counts against the chat model's verdict.
    @MainActor
    static func contextPlan(_ r: ModelResolution, params: ContextInitParams, residentLLMBytes: UInt64)
        -> (automatic: Int, trained: Int, effective: Int, ceiling: UInt64, others: UInt64, projector: UInt64) {
        let file = ((r.path ?? r.id) as NSString).lastPathComponent
        let ceiling = MemoryBudget.ceiling()
        let search = EmbedderModel.shared
        let others = othersBytes(residentLLMBytes: residentLLMBytes).saturatingSub(search.isLoaded ? search.residentBytes : 0)
        let rec = LocalModelStore.shared.record(fileName: file)
        let projector = r.projectorBytes > 0 ? r.projectorBytes : (r.entry?.mmproj.map { UInt64($0.sizeBytes) } ?? UInt64(max(rec?.mmprojSizeBytes ?? 0, 0)))
        let geo = r.path.flatMap { ModelGeometry.read(path: $0) } ?? r.entry?.geometry
        let trained = geo?.contextLength ?? 0
        // A load keeps f16 KV on hybrid architectures, so the plan sizes them that way too.
        let sized = geo.map { ContextInitParams.hybridArchitectures.contains($0.arch) } == true ? params.withF16KV() : params
        let auto = ContextSizing.automatic(geometry: geo, trained: trained, weightsBytes: r.fileBytes, params: sized, anchorMB: r.entry?.measuredLoadMB,
                                           reserveBytes: projector > 0 ? projector + MemoryEstimator.visionEncoderBufferBytes : 0)
        return (auto, trained, ContextSizing.effective(userValue: params.nCtx, automatic: auto, trained: trained), ceiling, others, projector)
    }

    /// The context a load of the model `id` (file name or catalog id) uses: the user's value for that model, else the automatic size.
    /// The loaded context's own size is `LocalLlamaProvider.contextTokens`.
    @MainActor
    static func plannedContext(forModelID id: String, residentLLMBytes: UInt64 = 0) -> Int {
        let r = ModelResolver.resolve(id)
        let file = ((r.path ?? r.id) as NSString).lastPathComponent
        let p = (SettingsStore.shared.contextParams(forModelID: file) ?? ContextInitParams()).normalized()
        return contextPlan(r, params: p, residentLLMBytes: residentLLMBytes).effective
    }

    /// Verdict for a model about to replace the resident one: `others + weights + estimated footprint` against the
    /// freshly measured ceiling.
    ///
    /// `withVision`: the paired projector and the encoder buffer count too (V01). The projector size comes from the resolution, else from
    /// the model's `LocalModelStore` record (HF models paired at download time).
    @MainActor
    static func classify(_ r: ModelResolution, residentLLMBytes: UInt64, withVision: Bool = false) -> (fit: ModelFit, needMB: Double, headroomMB: Double) {
        // The model's own saved load config (n_batch / n_ubatch / KV types / context size), not just n_ctx: a 4096 n_ubatch on a
        // 262k-vocab model reserves ~4 GB of logits that an n_ctx-only estimate never sees (D06).
        let file = ((r.path ?? r.id) as NSString).lastPathComponent
        var params = (SettingsStore.shared.contextParams(forModelID: file) ?? ContextInitParams()).normalized()
        let plan = contextPlan(r, params: params, residentLLMBytes: residentLLMBytes)
        let ceiling = plan.ceiling, projector = plan.projector
        let others = plan.others + (withVision ? 0 : MemoryBudget.visionBytes)   // a loaded projector is resident either way
        // The memory gate judges the model at its automatic context size: a larger size the user chose is warned about in Settings
        // and allowed, so it never makes the gate reject or replace the model.
        params.nCtx = plan.automatic
        let search = EmbedderModel.shared
        var est = MemoryEstimator.estimate(r, params: params)
        if withVision, projector > 0 { est = est.withVision(projectorBytes: projector) }
        let f = classify(projectedBytes: others + est.totalBytes, ceilingBytes: ceiling)
        let searchFits = search.fits(beside: others + est.totalBytes, ceilingBytes: ceiling)
        logger.info("[model] fit id=\(r.id) n_ctx=\(plan.automatic) chosen=\(plan.effective) auto=\(plan.automatic) trained=\(plan.trained) need_mb=\(MemoryBudget.mb(est.totalBytes)) vision=\(withVision) others_mb=\(MemoryBudget.mb(others)) ceiling_mb=\(MemoryBudget.mb(ceiling)) src=\(est.source) fit=\(f.rawValue) search_mb=\(MemoryBudget.mb(search.residentBytes)) search=\(searchFits ? "hybrid" : "full-text")")
        return (f, MemoryBudget.mb(est.totalBytes), MemoryBudget.mb(ceiling.saturatingSub(others)))
    }
}

extension UInt64 {
    fileprivate func saturatingSub(_ o: UInt64) -> UInt64 { self > o ? self - o : 0 }
}

/// Load lifecycle of the LLM (shown on the face/drawer by D06; P01 owns the state and the `[model] load` log).
enum ModelLoadState: Equatable, Sendable {
    case idle
    case unloading
    case loading(String)
    case ready(String)
    case failed(String)

    /// Unloading or loading: the face shows its thinking-style state.
    var isBusy: Bool {
        switch self {
        case .unloading, .loading: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .idle: return "idle"
        case .unloading: return "unloading"
        case .loading(let id): return "loading:\(id)"
        case .ready(let id): return "ready:\(id)"
        case .failed(let r): return "failed:\(r)"
        }
    }
}
