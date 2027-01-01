#if DEBUG
import Foundation

/// Perception mode harness (spec section K). `perception_reflect` runs a reflection now; the `state` command's `perception` section carries
/// what each part of the mode did (`perception.reflection`: when it last ran and what came of it).
@MainActor
enum HarnessCommandsPerception {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        func reflection() -> ReflectionJob? { pipeline.idle.jobs.compactMap { $0 as? ReflectionJob }.first }

        h.registerState("perception") {
            ["reflection": reflection()?.json ?? NSNull()] as [String: Any]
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
    }
}
#endif
