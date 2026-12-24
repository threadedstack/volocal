#if DEBUG
import Foundation
import Metal
import UIKit

/// D05 harness: the `memory` report (per-component deltas, estimator vs actual, fit per catalog model, the
/// `probe:"all-catalog"` no-load estimate table) and `lifecycle_probe` (drives the real background / foreground /
/// memory-warning notification paths of the LLM provider).
@MainActor
enum HarnessCommandsMemory {
    static func augment(_ base: [String: Any], args: [String: Any], pipeline: VoicePipeline) async -> [String: Any] {
        var out = base
        let llm = pipeline.llmManager.local
        let deltas = MemoryBudget.componentDeltas
        var per: [String: Any] = [:]
        for k in ["stt", "tts", "llm"] { per[k] = MemoryBudget.mb(deltas[k] ?? 0) }
        per["llmCheckpoint"] = MemoryBudget.mb(MemoryBudget.llmCheckpointBytes)
        out["perComponent"] = per
        out["llm"] = [
            "loaded": llm.isModelLoaded, "parkedForBackground": llm.parkedForBackground,
            "estimate": llm.lastEstimate?.json ?? NSNull(), "measuredResidentMB": llm.loadReport?.measuredResidentMB ?? 0,
            "nCtx": llm.context?.contextSize ?? 0,
        ] as [String: Any]
        out["lifecycle"] = lifecycle(llm)

        let profile = DeviceTierClassifier.current()
        let catalog = await ModelCatalog.resolve(refreshEnabled: false, tier: profile.tier)
        let ceiling = MemoryBudget.ceiling()
        let others = ModelFit.othersBytes(residentLLMBytes: llm.modelSizeBytes)
        out["othersMB"] = MemoryBudget.mb(others)
        if let d = MTLCreateSystemDefaultDevice() {
            out["gpuAllocatedMB"] = MemoryBudget.mb(UInt64(d.currentAllocatedSize))
            out["gpuWorkingSetMB"] = MemoryBudget.mb(UInt64(d.recommendedMaxWorkingSetSize))
        }
        var fit: [String: String] = [:]
        var detail: [String: Any] = [:]
        for e in catalog.entries {
            let f = ModelCatalog.fit(e, ceilingBytes: ceiling, othersBytes: others, params: llm.contextParams)
            fit[e.id] = ModelFit.name(f.verdict)
            if (args["probe"] as? String) == "all-catalog" { detail[e.id] = f.json }
        }
        out["fit"] = fit
        if (args["probe"] as? String) == "all-catalog" { out["catalogEstimates"] = detail; out["probe"] = "all-catalog" }
        return out
    }

    static func lifecycle(_ llm: LocalLlamaProvider) -> [String: Any] {
        ["parked": llm.parkedForBackground, "backgroundUnloads": llm.backgroundUnloads, "lastParkFreedMB": llm.lastParkFreedMB,
         "reloadCount": llm.reloadCount, "lastReloadMs": llm.lastReloadMs, "reloadBudgetMs": LocalLlamaProvider.reloadBudgetMs,
         "memoryWarnings": llm.memoryWarnings, "lastWarningDroppedMB": llm.lastWarningDroppedMB,
         "isInactive": llm.isInactive]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        // lifecycle_probe{op: background|foreground|warning}
        // est_probe{model, params?}: unload the LLM, settle, load `model` with `params`, run one short turn, settle, and
        // compare the estimator's footprint prediction with the real phys_footprint growth (`[mem] est= actual=`).
        h.register("est_probe") { args in
            let mgr = pipeline.llmManager
            let llm = mgr.local
            let key = (args["model"] as? String) ?? "default"
            guard let path = key == "default" ? ModelRegistry.llmModelPath : ModelResolver.resolve(key).path else {
                throw HarnessError("model not on disk: \(key)")
            }
            llm.contextParams = try ContextInitParams().applying((args["params"] as? [String: Any]) ?? [:])
            mgr.unloadModel()
            let base = await MemoryBudget.settledFootprint()
            let metalCold = !MetalRuntime.isWarm
            try await mgr.swapModel(path: path)
            var text = ""
            let saved = llm.maxTokens
            llm.maxTokens = 24
            for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Say hello in a few words.")]) { text += t }
            llm.maxTokens = saved
            let after = await MemoryBudget.settledFootprint()
            let ck = MemoryBudget.llmCheckpointBytes
            let actual = after > base ? after - base : 0
            let r = llm.loadReport
            var p = ContextInitParams()
            if let r { p.nCtx = r.nCtx; p.nBatch = r.nBatch; p.nUBatch = r.nUBatch; p.cacheTypeK = r.cacheTypeK; p.cacheTypeV = r.cacheTypeV; p.flashAttn = r.flashAttn }
            let geo = ModelGeometry.read(path: path)
            let est = MemoryEstimator.estimate(geometry: geo, weightsBytes: llm.modelSizeBytes, params: p,
                                               anchorMB: ModelResolver.entry(for: (path as NSString).lastPathComponent)?.measuredLoadMB,
                                               metalCold: metalCold)
            let wanted = est.footprintBytes + ck
            let err = MemoryEstimator.errorPercent(estimateBytes: wanted, actualBytes: actual)
            let cat = [String(MemoryBudget.mb(est.footprintBytes)), String(MemoryBudget.mb(ck)), String(MemoryBudget.mb(actual))]
            VLog.logger("mem").info("[mem] est=\(cat[0])+ck\(cat[1]) actual=\(cat[2]) err=\(err.map { String($0) } ?? "n/a")% arch=\(geo?.arch ?? "?") n_ctx=\(p.nCtx) n_ubatch=\(p.nUBatch ?? 0)")
            return ["model": (path as NSString).lastPathComponent, "arch": geo?.arch ?? "", "nCtx": p.nCtx, "nUBatch": p.nUBatch ?? 0,
                    "estMB": MemoryBudget.mb(est.footprintBytes), "checkpointMB": MemoryBudget.mb(ck), "estWithCheckpointMB": MemoryBudget.mb(wanted),
                    "actualMB": MemoryBudget.mb(actual), "errorPercent": err ?? NSNull(), "parts": est.json, "reply": text,
                    "footprintMB": MemoryBudget.mb(after)] as [String: Any]
        }
        h.register("lifecycle_probe") { args in
            let llm = pipeline.llmManager.local
            let nc = NotificationCenter.default
            switch (args["op"] as? String) ?? "" {
            case "background":
                nc.post(name: UIApplication.willResignActiveNotification, object: nil)
                nc.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            case "foreground":
                let before = llm.reloadCount
                nc.post(name: UIApplication.willEnterForegroundNotification, object: nil)
                nc.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                let deadline = Date().addingTimeInterval(30)
                while llm.parkedForBackground, llm.reloadCount == before, Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
            case "warning":
                nc.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            default:
                throw HarnessError("op must be background|foreground|warning")
            }
            var out = lifecycle(llm)
            out["modelLoaded"] = llm.isModelLoaded
            out["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint())
            return out
        }
    }
}

extension ModelFit {
    static func name(_ v: CatalogFitVerdict) -> String { v == .over ? ModelFit.wontFit.rawValue : v.rawValue }
}
#endif
