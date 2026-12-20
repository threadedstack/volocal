import Foundation

private let logger = VLog.logger("model")


/// How a model id (catalog id or file name) resolves.
struct ModelResolution: Equatable {
    let id: String
    let entry: CatalogEntry?
    /// Absolute path when the file is on disk and larger than a stub, else nil (not downloaded).
    let path: String?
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
        return ModelResolution(id: e?.hfFilename ?? key, entry: e, path: path)
    }
}

/// Memory-fit verdict for a model (D05 grows this into the full estimator; same classes).
enum ModelFit: String, Sendable {
    case fits, tight, wontFit

    /// `need` = weights (mmap resident) + KV/compute/margin allowance. `headroom` = the jetsam ceiling minus
    /// everything resident that is NOT the LLM (STT, TTS, app), because a swap unloads the old LLM first.
    static func classify(needBytes: UInt64, headroomBytes: UInt64) -> ModelFit {
        if needBytes > headroomBytes { return .wontFit }
        if Double(needBytes) > 0.85 * Double(headroomBytes) { return .tight }
        return .fits
    }

    static func needBytes(fileBytes: UInt64, nCtx: Int) -> UInt64 {
        // weights + ~0.12 MB per context token (KV, f16, small models) + 300 MB compute buffers + 5% margin.
        let kv = UInt64(nCtx) * 125_000
        return UInt64(Double(fileBytes + kv + 300_000_000) * 1.05)
    }

    /// Headroom for a model about to replace the resident one.
    @MainActor
    static func headroom(residentLLMBytes: UInt64) -> UInt64 {
        let ceiling = MemoryBudget.ceiling()
        let others = MemoryBudget.footprint().saturatingSub(residentLLMBytes)
        return ceiling.saturatingSub(others)
    }

    @MainActor
    static func classify(_ r: ModelResolution, nCtx: Int, residentLLMBytes: UInt64) -> (fit: ModelFit, needMB: Double, headroomMB: Double) {
        let need = needBytes(fileBytes: r.fileBytes, nCtx: nCtx)
        let room = headroom(residentLLMBytes: residentLLMBytes)
        let f = classify(needBytes: need, headroomBytes: room)
        logger.info("[model] fit id=\(r.id) need_mb=\(MemoryBudget.mb(need)) headroom_mb=\(MemoryBudget.mb(room)) fit=\(f.rawValue)")
        return (f, MemoryBudget.mb(need), MemoryBudget.mb(room))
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
