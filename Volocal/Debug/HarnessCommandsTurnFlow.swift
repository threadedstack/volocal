#if DEBUG
import Foundation

/// Turn flow harness (conversation-feel plan L4): the per-turn latency breakdown, the acknowledgement's state, and the controls the device check needs
/// (switches, the predictor's seed, injected partial transcripts).
@MainActor
enum HarnessCommandsTurnFlow {
    static func state(pipeline: VoicePipeline) -> [String: Any] {
        let durations = pipeline.backchannelDurations()
        return ["partialPrefill": pipeline.partialPrefillEnabled,
                "predictor": ["samples": pipeline.latencyPredictor.samples, "median": pipeline.latencyPredictor.median.map { $0 as Any } ?? NSNull()],
                "renderedMs": durations.mapValues { ($0 * 1000).rounded() }, "phrases": BackchannelForm.allPhrases,
                "partialPrefillRuns": pipeline.partialPrefillRuns, "llmPartialPrefillCount": pipeline.llmManager.local.partialPrefillCount,
                "cacheFiles": ((try? FileManager.default.contentsOfDirectory(atPath: pipeline.backchannelCache.directory.path)) ?? []).sorted()]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // turn_flow {prefill?, seed?: [ms], render?: true, reset?: true}: the partial-read switch, the predictor's recent latencies, rendering the
        // acknowledgements now (returns when they are all there), forgetting the last spoken one.
        h.register("turn_flow") { args in
            if let p = args["prefill"] as? Bool { pipeline.partialPrefillEnabled = p }
            if let seed = args["seed"] as? [Double] { pipeline.latencyPredictor.replace(with: seed) }
            else if let seed = args["seed"] as? [Int] { pipeline.latencyPredictor.replace(with: seed.map(Double.init)) }
            if args["reset"] as? Bool == true { pipeline.debugResetTurnFlow() }
            if args["render"] as? Bool == true { await pipeline.debugRenderBackchannels() }
            return state(pipeline: pipeline)
        }

        // turn_latency {last?: n}: the measured turns (stage times in ms from the end of the utterance) and the acknowledgement of each.
        h.register("turn_latency") { args in
            let n = (args["last"] as? Int) ?? 10
            return ["turns": pipeline.turnLatencies.suffix(n).map(\.report), "state": state(pipeline: pipeline)]
        }

        // inject_partials {partials: [text], final: text}: the recogniser's partial transcripts one after another (each is read by the model before the
        // next arrives, as at a speaking pace slower than the read), then the final transcript. Returns once the turn has begun; `wait_turn` follows.
        h.register("inject_partials") { args in
            guard let partials = args["partials"] as? [String], let final = args["final"] as? String else { throw HarnessError("missing partials/final") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            HarnessCommands.harnessTurnMark = (pipeline.debugTurnsBegun, pipeline.conversationHistory.last?.id)
            for p in partials { await pipeline.debugPartial(p) }
            pipeline.sttManager.partialResult = ""
            pipeline.debugInjectUtterance(final)
            return ["partials": partials.count, "prefillRuns": pipeline.partialPrefillRuns]
        }
    }
}
#endif
