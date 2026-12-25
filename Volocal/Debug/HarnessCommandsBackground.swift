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

        // Waits inside the app (no polling by the script) for `for`: `prewarm` (the last reply is final and its prefix is read; a build may still be running after it), `build` (the build
        // lane holds cells), `swap` (a step swapped or rewrote in place since `after` = the swap count the caller read) or `idle` (no job runs
        // and none is waiting). Returns `bg_state`'s background part and the wait.
        h.register("bg_wait") { args in
            let what = (args["for"] as? String) ?? "idle"
            let timeout = (args["timeout"] as? Double) ?? Double((args["timeout"] as? Int) ?? 60)
            let after = (args["after"] as? Int) ?? (local.background.swaps + local.background.inPlaceRewrites)
            let t0 = Date()
            @MainActor func reached() async -> Bool {
                switch what {
                case "prewarm":
                    guard let p = pipeline.idle.jobs.compactMap({ $0 as? PrewarmJob }).first else { return false }
                    // The prefix of the conversation as it is now is read (not an earlier one), and the prewarm is not the job running.
                    guard local.background.exchangesFinal(), pipeline.idle.runningJob != PrewarmJob.jobName, let t = await local.prewarmTarget() else { return false }
                    return t.key == p.doneKey
                case "build":
                    guard let ctx = local.context else { return false }
                    return await ctx.jobResident(.build) > 0
                case "swap": return local.background.swaps + local.background.inPlaceRewrites > after
                case "idle": return pipeline.idle.runningJob == nil && !pipeline.idle.pending
                default: return false
                }
            }
            guard ["prewarm", "build", "swap", "idle"].contains(what) else { throw HarnessError("for: prewarm | build | swap | idle") }
            while Date().timeIntervalSince(t0) < timeout {
                if await reached() { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            let ok = await reached()
            return ["reached": ok, "waitedMs": Date().timeIntervalSince(t0) * 1000, "background": local.background.json, "idle": pipeline.idle.json] as [String: Any]
        }

        // Main's limits on the live history (a few turns and a few hundred tokens in the window, 80 entries in RAM) would hide a full window: lifted
        // while a check holds the window full, and put back by `on:false` (C03 part 2 deletes them, and this with them). `historyCapLifted` is
        // recorded in the evidence.
        var saved: (window: HistoryWindow.Config, cap: Int?)?
        h.register("history_lift") { args in
            if (args["on"] as? Bool) == false {
                if let s = saved { local.historyWindow = s.window; pipeline.debugHistoryEntryLimit = s.cap }
                saved = nil
            } else if saved == nil {
                saved = (local.historyWindow, pipeline.debugHistoryEntryLimit)
                local.historyWindow.maxTurns = local.contextTokens
                local.historyWindow.maxTokens = local.contextTokens
                local.historyWindow.slackTurns = 0
                pipeline.debugHistoryEntryLimit = Int.max
            }
            return ["historyCapLifted": saved != nil, "maxTurns": local.historyWindow.maxTurns, "maxTokens": local.historyWindow.maxTokens] as [String: Any]
        }

        // Seeds `exchanges` exchanges of `messageTokens` tokens each (measured with the loaded tokenizer) in front of what the conversation
        // holds (`keep`), so a window can be filled to a size the arithmetic names. No LLM, no speech.
        h.register("bg_seed") { args in
            guard let ctx = local.context else { throw HarnessError("no model loaded") }
            let n = (args["exchanges"] as? Int) ?? 0
            let per = max(1, (args["messageTokens"] as? Int) ?? 90)
            let first = (args["first"] as? Int) ?? 0
            var msgs: [(ConversationMessage.Role, String)] = []
            if (args["keep"] as? Bool) == true { msgs = pipeline.conversationHistory.map { ($0.role, $0.rawText ?? $0.text) } }
            for i in 0..<n {
                msgs.append((.user, HarnessCommandsContext.ProbeText.passage("history user \(first + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                msgs.append((.assistant, HarnessCommandsContext.ProbeText.passage("history reply \(first + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
            }
            pipeline.debugSeedHistory(msgs)
            return ["messages": pipeline.conversationHistory.count, "exchanges": pipeline.conversationHistory.filter { $0.role == .user }.count] as [String: Any]
        }

        // Appends exchanges (no reset: the break measurement stays) until the step is `margin` exchanges short of being due, by the arithmetic of 4.4
        // over what is measured now (an exchange adds the window's mean size). Needs `v` and `b` (a turn or two have run) for the rebuild paths.
        h.register("bg_fill") { args in
            guard let ctx = local.context else { throw HarnessError("no model loaded") }
            guard let n = await local.stepNumbers() else { throw HarnessError("no window to fill: run a turn first") }
            let margin = (args["margin"] as? Int) ?? 3
            let per = max(1, (args["messageTokens"] as? Int) ?? 90)
            guard n.measurements != nil || n.path == .inPlace || n.path == .remote, !n.exchanges.isEmpty else { throw HarnessError("v and b are not measured yet: run a turn first") }
            let e = Int((Double(n.exchanges.reduce(0, +)) / Double(n.exchanges.count)).rounded())
            let m = n.measurements ?? StepMeasurements(exchange: Double(e), readSpeed: 0, breakSeconds: 0)
            var virtual = n.exchanges, added = 0
            func due(_ x: [Int]) -> Bool {
                CompactionStep.plan(path: n.path, free: n.historyRoom - x.reduce(0, +), fixed: n.fixed, exchanges: x, notes: [], StepMeasurements(exchange: Double(x.reduce(0, +)) / Double(x.count), readSpeed: m.readSpeed, breakSeconds: m.breakSeconds)).due
            }
            guard !due(virtual) else { return ["added": 0, "alreadyDue": true] as [String: Any] }
            while !due(virtual + [e]) { virtual.append(e); added += 1; if virtual.reduce(0, +) > n.historyRoom { break } }
            let count = max(0, added - margin)
            var msgs: [(ConversationMessage.Role, String)] = []
            for i in 0..<count {
                msgs.append((.user, HarnessCommandsContext.ProbeText.passage("fill user \(i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                msgs.append((.assistant, HarnessCommandsContext.ProbeText.passage("fill reply \(i)", tokens: per, count: { ctx.tokenCountNow($0) })))
            }
            pipeline.debugAppendHistory(msgs)
            return ["added": count, "untilDue": added, "meanExchangeTokens": e, "messages": pipeline.conversationHistory.count] as [String: Any]
        }

        // The last reply's stored text changes (what a barge-in leaves once the text has settled): a build in progress goes back to the last
        // prompt position that still matches.
        h.register("bg_edit_last") { args in
            guard let text = args["text"] as? String, let i = pipeline.conversationHistory.lastIndex(where: { $0.role == .assistant }) else { throw HarnessError("needs text and a reply in the history") }
            pipeline.conversationHistory[i].rawText = text   // what the prompt re-reads
            pipeline.conversationHistory[i].tokens = nil
            pipeline.idle.poke()
            return ["edited": i] as [String: Any]
        }

        // One spoken turn (an injected recording in Documents) timed from the end of the utterance, with what the audio did and the job
        // scheduler's stops (`HarnessCommandsContext.spokenTurn`).
        h.register("bg_turn") { args in
            guard let rel = args["audio"] as? String else { throw HarnessError("needs audio") }
            var o = try await HarnessCommandsContext.spokenTurn(pipeline, rel, limitS: (args["limitS"] as? Double) ?? 300)
            o["underruns"] = pipeline.sharedAudio.starvations
            o["stops"] = pipeline.idle.stops
            o["lastStop"] = pipeline.idle.lastStopReason ?? NSNull()
            return o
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
