#if DEBUG
import Foundation
import UIKit

/// Perception mode harness (spec section K). `perception_reflect` runs a reflection now; `perception_tick`, `perception_acts` and the seeding commands
/// drive the loop; the `state` command's `perception` section carries what each part did (`reflection`, `loop`).
@MainActor
enum HarnessCommandsPerception {
    static func loopState(pipeline: VoicePipeline) -> [String: Any] {
        var out = pipeline.perceptionJob.json
        out["inTurn"] = pipeline.proactive != nil
        out["lastSpoke"] = PerceptionStore.shared.lastSpoke.map { $0.timeIntervalSince1970 } ?? NSNull()
        return out
    }

    static func actsJSON(_ store: PerceptionStore = .shared) -> [[String: Any]] {
        store.snapshot.acts.map { a in
            let (kind, text): (String, String)
            switch a.kind {
            case .said(let s): (kind, text) = ("said", s)
            case .face(let m): (kind, text) = ("face", m)
            case .looked: (kind, text) = ("looked", "")
            case .noted(let s): (kind, text) = ("noted", s)
            }
            return ["time": a.time.timeIntervalSince1970, "kind": kind, "text": text, "outcome": a.outcome.rawValue]
        }
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        func reflection() -> ReflectionJob? { pipeline.idle.jobs.compactMap { $0 as? ReflectionJob }.first }

        h.registerState("perception") {
            ["reflection": reflection()?.json ?? NSNull(), "loop": loopState(pipeline: pipeline)].merging(PerceptionSenses.current?.json ?? ["running": false]) { a, _ in a } as [String: Any]
        }

        // `perception_reflect {}`: one reflection now, whether or not anything happened since the last one. Returns what was sent (`system`, `user`),
        // whether the answer parsed, the agenda it gave (`intentions`), the new facts saved (`facts`) and the model's text (`raw`).
        h.register("perception_reflect") { _ in
            guard let job = reflection() else { throw HarnessError("no reflection job") }
            let o = await job.reflect()
            return ["sent": o.sent, "parsed": o.parsed, "problem": o.problem ?? NSNull(),
                    "intentions": (o.output?.intentions ?? []).map { ["what": $0.what, "when": $0.when, "why": $0.why] },
                    "questions": o.output?.questions ?? [], "facts": o.factsSaved, "factsAnswered": o.output?.facts ?? [],
                    "raw": o.raw ?? NSNull(), "system": o.system ?? NSNull(), "user": o.user ?? NSNull(), "dropped": o.dropped] as [String: Any]
        }

        // perception_tick {}: builds a situation report now, asks the decision step and sends it as a proactive turn unless that said quiet; returns when the
        // reply is decided (quiet, spoken or a face change; the speech itself may still be playing).
        // {sent, quiet, spoke, outcome, text, reason?, report, decision?: {answer, text, ms, maxTokens}, requests: [decision|turn, ...] in the order sent}
        h.register("perception_tick") { _ in
            pipeline.debugEnterListeningPhase()
            let before = pipeline.llmManager.remoteIfBuilt?.debugRequestOrder.count ?? 0
            @MainActor func order() -> [String] { Array((pipeline.llmManager.remoteIfBuilt?.debugRequestOrder ?? []).dropFirst(before)) }
            guard let report = await pipeline.perceptionJob.send() else {
                return ["sent": false, "reason": "a turn cannot start now (phase \(pipeline.state), speaking, or the user is talking)"] as [String: Any]
            }
            var out: [String: Any] = ["sent": true, "quiet": false, "spoke": false, "text": "", "report": report.text]
            if let d = pipeline.perceptionJob.lastDecision {
                out["decision"] = ["answer": d.answer.rawValue, "text": d.text, "ms": d.ms, "maxTokens": d.maxTokens,
                                   "longestTag": PerceptionDecision.longestTag] as [String: Any]
            }
            // Quiet by decision: no turn was started, so there is nothing more to wait for.
            guard let turn = pipeline.proactive else {
                out["quiet"] = true; out["outcome"] = "quiet"; out["reason"] = "decision"; out["requests"] = order()
                return out
            }
            let outcome = await turn.settled()
            out["outcome"] = outcome.name
            out["requests"] = order()
            out["spokeVia"] = pipeline.perceptionJob.spokeVia?.rawValue ?? NSNull()
            out["paths"] = turn.paths.map(\.rawValue)
            out["suppressed"] = turn.suppressed
            switch outcome {
            case .quiet(let r): out["quiet"] = true; out["reason"] = r.rawValue
            case .said(let t): out["spoke"] = true; out["text"] = t
            case .face(let m): out["face"] = m
            case .interrupted: break
            }
            return out
        }

        // perception_observe {sense, text} / perception_overheard {text, speaker?}: what a sense would have written, and the event that follows it.
        h.register("perception_observe") { args in
            guard let sense = args["sense"] as? String, let text = args["text"] as? String else { throw HarnessError("perception_observe needs sense and text") }
            PerceptionStore.shared.observe(sense, text)
            return ["ok": true]
        }
        h.register("perception_overheard") { args in
            guard let text = args["text"] as? String else { throw HarnessError("perception_overheard needs text") }
            PerceptionStore.shared.overheard(text, speaker: (args["speaker"] as? String) ?? "someone")
            return ["ok": true]
        }

        // perception_acts {}: the companion's acts with their outcomes, and whether it is backing off.
        h.register("perception_acts") { _ in
            ["acts": actsJSON(), "suppressed": pipeline.perceptionJob.suppressed] as [String: Any]
        }

        // perception_state {}: the same, as a command result.
        h.register("perception_state") { _ in PerceptionSenses.current?.json ?? ["running": false, "sound": false] }


        // perception_glance {force?}: a camera glance now; the text the Mac described, or why there is none.
        h.register("perception_glance") { args in
            switch await PerceptionSenses.shared.glance(force: (args["force"] as? Bool) ?? true) {
            case .text(let t): return ["text": t]
            case .none(let why): throw HarnessError(why)
            }
        }

        // perception_report {}: marks a report as built now (what the loop does), so the next final is judged against it.
        h.register("perception_report") { _ in
            PerceptionStore.shared.reportBuilt(at: Date())
            return ["addressed": PerceptionStore.shared.isAddressed]
        }

        // perception_mic {}: whether the microphone is live, as the app sees it (engine running, STT listening), and the app state.
        h.register("perception_mic") { _ in
            ["listening": pipeline.sttManager.isListening, "engineRunning": pipeline.sharedAudio.engineIsRunning,
             "appState": ["active", "inactive", "background"][UIApplication.shared.applicationState.rawValue],
             "inputCallbacks": pipeline.sharedAudio.bridge.inputTapCount]
        }
    }
}
#endif
