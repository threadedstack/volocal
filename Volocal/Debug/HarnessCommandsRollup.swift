#if DEBUG
import Foundation

/// T05 harness (context plan 4.3): `rollup_state` reads what the scheduled summaries have done and what is still due, `rollup_clock` moves the
/// clock the summaries read ("now"), so days and periods that ended long ago are due without waiting for them.
@MainActor
enum HarnessCommandsRollup {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // The summaries saved (span, dates, size, writer and what each was written from; no text), the job's passes, and what is due now. `nothingDue`
        // is true when no day or period is waiting. With `poke` the scheduler is asked to look again first.
        h.register("rollup_state") { args in
            if (args["poke"] as? Bool) == true { pipeline.idle.poke() }
            await pipeline.memoryContext.refresh()
            let count = pipeline.llmManager.local.tokenCounter
            let entries = pipeline.memoryContext.entries
            var out: [String: Any] = (await pipeline.idle.jobs.compactMap { $0 as? RollupJob }.first?.state()) ?? ["registered": false]
            out["summaries"] = entries.filter { $0.level != .note }.map { e -> [String: Any] in
                ["id": e.id.uuidString, "level": e.level.rawValue, "first": e.firstSeq, "last": e.lastSeq, "start": e.startTs.timeIntervalSince1970,
                 "end": e.endTs.timeIntervalSince1970, "tokens": count(e.text), "model": e.model ?? NSNull(), "sourceLevel": e.sourceLevel]
            }
            out["notes"] = entries.filter { $0.level == .note }.count
            out["now"] = (pipeline.debugNow ?? Date()).timeIntervalSince1970
            out["summariseEvery"] = SettingsStore.shared.memory.summariseEvery.rawValue
            return out
        }

        // rollup_clock {now?: seconds since 1970, daysAhead?: n} | {}: the clock of the summaries. `daysAhead` moves it forward from the real
        // time; no argument puts the real clock back.
        h.register("rollup_clock") { args in
            if let n = args["now"] as? Double { pipeline.debugNow = Date(timeIntervalSince1970: n) }
            else if let d = args["daysAhead"] as? Double { pipeline.debugNow = Date().addingTimeInterval(d * 86_400) }
            else { pipeline.debugNow = nil }
            pipeline.idle.poke()
            return ["now": (pipeline.debugNow ?? Date()).timeIntervalSince1970, "moved": pipeline.debugNow != nil] as [String: Any]
        }
    }
}
#endif
