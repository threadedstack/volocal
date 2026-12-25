#if DEBUG
import Foundation

/// C02 harness (context plan 4.4, 4.5): `bg_state` reads the background work (mechanism, lanes, scheduler, measured quantities),
/// `step_state` the arithmetic of the compaction step over what is measured now, `side_build` starts a build now.
@MainActor
enum HarnessCommandsBackground {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let local = pipeline.llmManager.local

        func jobs() -> [String: Any] {
            var o: [String: Any] = [:]
            for j in pipeline.idle.jobs {
                if let p = j as? PrewarmJob { o[p.name] = p.json }
                if let b = j as? BuildReadJob { o[b.name] = b.json }
            }
            return o
        }

        // The background work: what C01 proved for the loaded model, the lanes of the context, the scheduler, the last prefix the turns saw.
        h.register("bg_state") { _ in
            var out = local.background.json
            out["jobs"] = jobs()
            out["idle"] = pipeline.idle.json
            out["nCtx"] = local.contextTokens
            out["exchangesFinal"] = local.background.exchangesFinal()
            if let ctx = local.context {
                out["lanes"] = ["live": await ctx.jobResident(.live), "build": await ctx.jobResident(.build),
                                "liveCells": await ctx.jobCells(.live), "buildCells": await ctx.jobCells(.build),
                                "sideSequence": ctx.hasSideSequence, "trimsInPlace": ctx.trimsInPlace, "checkpointBytes": await ctx.checkpointBytes,
                                "contextCells": ctx.contextSize] as [String: Any]
            }
            if let p = local.lastPrefix {
                out["lastPrefix"] = ["mode": p.mode.rawValue, "reused": p.reused, "total": p.tokens, "ms": p.ms, "maxChunkMs": p.maxChunkMs] as [String: Any]
            }
            out["historyStart"] = local.historyStart
            out["historyKept"] = local.lastHistoryKept
            out["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint())
            out["memoryWarnings"] = local.memoryWarnings
            return out
        }

        // The arithmetic of 4.4 now: `path` (inPlace | sharedCells | secondContext | remote; default the loaded model's mechanism), and for
        // `remote` the window of the endpoint (`window`, else the one the budget resolves).
        h.register("step_state") { args in
            var path = (args["path"] as? String).flatMap(StepPath.init(rawValue:))
            if let p = args["path"] as? String, path == nil { throw HarnessError("path: \(p) is not inPlace, sharedCells, secondContext or remote") }
            var window = args["window"] as? Int
            if path == .remote, window == nil { window = (await pipeline.llmManager.resolvedWindow()).tokens }
            return await local.stepReport(path: path, window: window)
        }

        // Starts a build now, naming how many of the oldest exchanges leave (`leaving`, default 1), through the real job: it runs in the
        // breaks, stops on every trigger and swaps when it has caught up. `wait` (seconds) returns when the swap has happened.
        h.register("side_build") { args in
            guard local.background.mechanism != nil else { throw HarnessError("no proven build mechanism for this model (context-calibration.json)") }
            let swapsBefore = local.background.swaps + local.background.inPlaceRewrites
            local.background.forcedLeaving = (args["leaving"] as? Int) ?? 1
            pipeline.idle.poke()
            if let wait = args["wait"] as? Double ?? (args["wait"] as? Int).map(Double.init), wait > 0 {
                let t0 = Date()
                while Date().timeIntervalSince(t0) < wait, local.background.swaps + local.background.inPlaceRewrites == swapsBefore {
                    pipeline.idle.poke()
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            return ["swapped": local.background.swaps + local.background.inPlaceRewrites > swapsBefore, "background": local.background.json] as [String: Any]
        }

        // Drops a build in progress and the step the harness asked for.
        h.register("side_build_cancel") { _ in
            local.background.resetBuild()
            await local.discardBuild()
            return local.background.json
        }
    }
}
#endif
