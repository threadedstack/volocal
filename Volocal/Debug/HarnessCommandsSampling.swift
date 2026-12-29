#if DEBUG
import Foundation
import LlamaSwift

private let logger = VLog.logger("harness")

/// A05 harness commands: `set_sampling`, `get_sampling`, `set_context_params`, `ctx_probe`, `ubatch_probe`.
@MainActor
enum HarnessCommandsSampling {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // Change SamplingParams on the live manager (any subset of keys; `reset: true` = model defaults).
        h.register("set_sampling") { args in
            let llm = pipeline.llmManager.local
            let store = SettingsStore.shared
            if (args["reset"] as? Bool) == true {
                llm.resetSamplingToModelDefaults()
                store.setSampling(nil, forModelID: store.activeModelID)
                return llm.sampling.json
            }
            llm.setSampling(try llm.sampling.applying(args))
            store.setSampling(llm.sampling, forModelID: store.activeModelID)   // A06: persisted per model
            return llm.sampling.json
        }
        h.register("get_sampling") { _ in
            let llm = pipeline.llmManager.local
            return ["sampling": llm.sampling.json, "userSet": llm.samplingIsUserSet,
                    "recommended": llm.ggufMeta?.recommendedSampling ?? [:], "ranges": SamplingParams.ranges.mapValues { ["min": $0.min, "max": $0.max, "step": $0.step] }] as [String: Any]
        }
        // Context params for the NEXT model load (A06 persists them); returns the params now in force.
        h.register("set_context_params") { args in
            let llm = pipeline.llmManager.local
            llm.contextParams = try llm.contextParams.applying(args)
            SettingsStore.shared.setContextParams(llm.contextParams, forModelID: SettingsStore.shared.activeModelID)
            return ["contextParams": llm.contextParams.json, "loaded": llm.loadReport?.json ?? NSNull()] as [String: Any]
        }

        // Loads `model` with the given context params on a THROW-AWAY context (the active LLM is unloaded first
        // and reloaded with its previous settings afterwards), generates a few greedy tokens, and reports the
        // load report (n_ubatch, KV types, retry, measuredResidentMB) plus footprint and prefill speed.
        h.register("ctx_probe") { args in
            let path = try HarnessCommandsGGUF.resolve(args["model"] as? String)
            let skipNormalize = (args["skipNormalize"] as? Bool) ?? false
            let params = try ContextInitParams().applying((args["params"] as? [String: Any]) ?? [:], normalize: !skipNormalize)
            let words = (args["promptTokens"] as? Int) ?? 200
            return try await withActiveModelParked(pipeline: pipeline) {
                var o = LlamaLoadOptions()
                o.params = params
                o.skipNormalize = skipNormalize
                let arch = (try? GGUFInfoStore.shared.metadata(path: path, trusted: true))?.arch ?? ""
                let fpBefore = MemoryBudget.footprint()
                let ctx = try LlamaContext.create(path: path, options: o)
                let fpAfter = MemoryBudget.footprint()
                var out = try await probeGeneration(ctx, words: words)
                out["footprintAfterGenMB"] = MemoryBudget.mb(MemoryBudget.footprint())
                out["model"] = (path as NSString).lastPathComponent
                out["arch"] = arch
                out["report"] = ctx.loadReport.json
                out["footprintBeforeMB"] = MemoryBudget.mb(fpBefore)
                out["footprintAfterMB"] = MemoryBudget.mb(fpAfter)
                out["footprintDeltaMB"] = MemoryBudget.mb(fpAfter > fpBefore ? fpAfter - fpBefore : 0)
                out["genOverBeforeMB"] = MemoryBudget.mb(MemoryBudget.footprint() > fpBefore ? MemoryBudget.footprint() - fpBefore : 0)
                return out
            }
        }

        // n_ubatch sweep on the same model: measuredResidentMB, footprint peak and prefill tok/s per value.
        h.register("ubatch_probe") { args in
            let path = try HarnessCommandsGGUF.resolve(args["model"] as? String)
            let values = (args["values"] as? [Int]) ?? [64, 128, 256]
            let words = (args["promptTokens"] as? Int) ?? 600
            let params = try ContextInitParams().applying((args["params"] as? [String: Any]) ?? [:])
            return try await withActiveModelParked(pipeline: pipeline) {
                var rows: [[String: Any]] = []
                for u in values {
                    var o = LlamaLoadOptions()
                    o.params = params
                    o.params.nUBatch = u
                    // phys_footprint high-water mark sampled every 25 ms across load + prefill + decode.
                    let peak = FootprintPeak()
                    let sampler = Task.detached { while !Task.isCancelled { peak.note(MemoryBudget.footprint()); try? await Task.sleep(for: .milliseconds(25)) } }
                    let baseline = MemoryBudget.footprint()
                    let ctx = try LlamaContext.create(path: path, options: o)
                    let afterCreate = MemoryBudget.footprint()
                    var row = try await probeGeneration(ctx, words: words)
                    let afterGen = MemoryBudget.footprint()
                    sampler.cancel()
                    row["nUBatch"] = u
                    row["report"] = ctx.loadReport.json
                    row["footprintBaselineMB"] = MemoryBudget.mb(baseline)
                    row["footprintAfterCreateMB"] = MemoryBudget.mb(afterCreate)
                    row["footprintAfterGenMB"] = MemoryBudget.mb(afterGen)
                    row["footprintPeakMB"] = MemoryBudget.mb(peak.value)
                    row["peakOverBaselineMB"] = MemoryBudget.mb(peak.value > baseline ? peak.value - baseline : 0)
                    row["availableMB"] = MemoryBudget.mb(MemoryBudget.available())
                    rows.append(row)
                    logger.info("[llm.local] ubatch_probe n_ubatch=\(u) measuredResidentMB=\(ctx.loadReport.measuredResidentMB) peak_over_baseline_mb=\(row["peakOverBaselineMB"] ?? 0) prefill_tps=\(row["prefillTokensPerSecond"] ?? 0)")
                    try await Task.sleep(for: .milliseconds(500))   // let the context deinit before the next load
                }
                return ["model": (path as NSString).lastPathComponent, "rows": rows, "config": buildConfig] as [String: Any]
            }
        }
    }

    /// Thread-safe high-water mark.
    final class FootprintPeak: @unchecked Sendable {
        private let lock = NSLock()
        private var v: UInt64 = 0
        func note(_ x: UInt64) { lock.lock(); v = max(v, x); lock.unlock() }
        var value: UInt64 { lock.lock(); defer { lock.unlock() }; return v }
    }

    static var buildConfig: String {
        #if PERF
        return "Perf"
        #else
        return "Debug"
        #endif
    }

    /// Prefill of ~`words` tokens then 8 greedy tokens: prefill tokens/s, TTFT, reply text.
    static func probeGeneration(_ ctx: LlamaContext, words: Int) async throws -> [String: Any] {
        var body = ""
        while await ctx.tokenCount(body) < words { body += "The quick brown fox jumps over the lazy dog near the river bank. " }
        let prompt = "<|im_start|>user\n\(body)\nSay hello.<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        var g = SamplingParams(); g.temperature = 0
        let t0 = FileLogSink.monotonicMs()
        let stats = try await ctx.completionInit(text: prompt, maxTokens: 48, addSpecial: false, sampling: g)
        var text = ""
        var ttft = 0.0
        var dec = Utf8StreamDecoder()
        var n = 0
        var tFirst = 0.0
        while let t = await ctx.completionLoop(id: stats.id) {
            if ttft == 0 { ttft = FileLogSink.monotonicMs() - t0; tFirst = FileLogSink.monotonicMs() }
            n += 1
            text += dec.append(t)
        }
        let decMs = FileLogSink.monotonicMs() - tFirst
        let decodeTps = (n > 1 && decMs > 0) ? Double(n - 1) / (decMs / 1000) : 0
        return ["promptTokens": stats.tokens, "prefillMs": stats.ms, "prefillChunks": stats.chunks, "maxChunkMs": stats.maxChunkMs,
                "prefillTokensPerSecond": stats.ms > 0 ? Double(stats.tokens) / (stats.ms / 1000) : 0,
                "ttftMs": ttft, "decodeTokens": n, "decodeTokensPerSecond": decodeTps, "reply": text + dec.flush()]
    }

    /// Unloads the app's LLM (frees its memory), runs `body`, then reloads the same model.
    static func withActiveModelParked<T>(pipeline: VoicePipeline, reload: Bool = true, _ body: () async throws -> T) async throws -> T {
        let llm = pipeline.llmManager.local
        let path = ModelRegistry.llmModelPath
        let wasLoaded = llm.isModelLoaded
        if wasLoaded { llm.unloadModel() }
        try await Task.sleep(for: .milliseconds(300))
        do {
            let r = try await body()
            try await Task.sleep(for: .milliseconds(300))
            if reload, wasLoaded, let path { try await llm.loadModel(path: path) }
            return r
        } catch {
            if reload, wasLoaded, let path { try? await llm.loadModel(path: path) }
            throw error
        }
    }
}
#endif
