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
                if let n = j as? NoteJob { o[n.name] = n.json }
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
            out["historyMessages"] = pipeline.conversationHistory.count
            out["model"] = pipeline.llmManager.loadedModelID ?? ""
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
            // `natural`: the step is the app's own (it is due by its arithmetic); nothing is forced, the call only observes it and injects.
            if (args["natural"] as? Bool) != true { local.background.forcedLeaving = (args["leaving"] as? Int) ?? 1 }
            pipeline.idle.poke()
            // `during`: the build is observed being read (the job running with cells in the build lane, a state condition) and the turn (`turn`: text) or the
            // recording (`audio`: a file in Documents) is injected from here, in the app, at that moment: the command's own round trip cannot let the build end first.
            if let during = args["during"] as? [String: Any], let ctx = local.context {
                let limit = (args["timeout"] as? Double) ?? Double((args["timeout"] as? Int) ?? 60)
                let t0 = Date()
                var seen = false
                while Date().timeIntervalSince(t0) < limit {
                    let playing = (during["whilePlaying"] as? Bool) != true || pipeline.state == .speaking   // optional: a reply still being played
                    if pipeline.idle.runningJob == BuildReadJob.jobName, await ctx.jobResident(.build) > 0, playing { seen = true; break }
                    try await Task.sleep(for: .milliseconds(2))
                }
                let state: [String: Any] = ["pipeline": "\(pipeline.state)", "running": pipeline.idle.runningJob ?? NSNull(), "buildEntries": await ctx.jobResident(.build), "buildCells": await ctx.jobCells(.build),
                                            "waitedMs": Date().timeIntervalSince(t0) * 1000]
                guard seen else { return ["injected": false, "during": state, "background": local.background.json] as [String: Any] }
                var inj: [String: Any]?
                if let text = during["turn"] as? String {
                    pipeline.debugInjectUtterance(text)
                    let t1 = Date()
                    while pipeline.currentResponse.isEmpty, Date().timeIntervalSince(t1) < 60 { try await Task.sleep(for: .milliseconds(5)) }
                } else if let rel = during["audio"] as? String {
                    inj = try await HarnessCommands.injectAudio(pipeline: pipeline, rel: rel)
                }
                var out: [String: Any] = ["injected": true, "during": state, "background": local.background.json]
                if let inj, let a = inj["startedAt"] as? Double, let b = inj["speechEndAt"] as? Double { out["recordingMs"] = (b - a) * 1000 }
                return out
            }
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
        // lane holds cells), `swap` (a step swapped or rewrote in place since `after` = the swap count the caller read), `step` (a step is running or has swapped since `after`) or `idle` (no job runs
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
                case "step": return local.background.current != nil || local.background.swaps + local.background.inPlaceRewrites > after
                case "idle": return pipeline.idle.runningJob == nil && !pipeline.idle.pending
                default: return false
                }
            }
            guard ["prewarm", "build", "swap", "step", "idle"].contains(what) else { throw HarnessError("for: prewarm | build | swap | step | idle") }
            // `timeout` is the stall allowance: the wait goes on while the background work advances (chunks read, cells held, steps swapped).
            @MainActor func signature() async -> [UInt64] {
                [WorkProgress.value, UInt64(await local.context?.jobResident(.build) ?? 0), UInt64(local.background.swaps + local.background.inPlaceRewrites)]
            }
            var seen = await signature()
            var lastMove = Date()
            while Date().timeIntervalSince(lastMove) < timeout {
                if await reached() { break }
                let now = await signature()
                if now != seen { seen = now; lastMove = Date() }
                try await Task.sleep(for: .milliseconds(25))
            }
            let ok = await reached()
            return ["reached": ok, "waitedMs": Date().timeIntervalSince(t0) * 1000, "background": local.background.json, "idle": pipeline.idle.json] as [String: Any]
        }

        // Starts listening (the STT stream is up when this returns) so a recording can be injected over a reply: `toggle_listening` returns before it is.
        h.register("listen_wait") { args in
            let timeout = (args["timeout"] as? Double) ?? Double((args["timeout"] as? Int) ?? 30)
            pipeline.debugEnsureSTTListening()
            let t0 = Date()
            while !pipeline.sttManager.isListening, Date().timeIntervalSince(t0) < timeout { try await Task.sleep(for: .milliseconds(25)) }
            return ["listening": pipeline.sttManager.isListening, "waitedMs": Date().timeIntervalSince(t0) * 1000] as [String: Any]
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
            // `pairs`: [[user, reply]] of natural lines used in order instead of the generated passages (a seed whose notes and fact lines read like a conversation).
            let pairs = (args["pairs"] as? [[String]])?.filter { $0.count == 2 } ?? []
            if !pairs.isEmpty {
                for p in pairs { msgs.append((.user, p[0])); msgs.append((.assistant, p[1])) }
            } else {
                for i in 0..<n {
                    msgs.append((.user, HarnessCommandsContext.ProbeText.passage("history user \(first + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                    msgs.append((.assistant, HarnessCommandsContext.ProbeText.passage("history reply \(first + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                }
            }
            pipeline.debugSeedHistory(msgs)
            // `notes: true`: the seeded exchanges get their notes straight away (one level-1 note per exchange, written like `timeline_seed` writes notes), so the
            // note job owes the check only its own turns and not a backlog of exchanges it never said.
            if (args["notes"] as? Bool) == true, let store = pipeline.timeline?.store {
                let seeded = pipeline.conversationHistory
                var i = 0
                while i + 1 < seeded.count {
                    let u = seeded[i], a = seeded[i + 1]
                    if let first = u.seq, let last = a.seq {
                        let label = String(u.text.prefix { $0 != ":" })
                        _ = try await store.putEntry(MemoryEntry(id: UUID(), level: .note, startTs: u.timestamp, endTs: a.timestamp, firstSeq: first, lastSeq: last,
                                                                 text: "Lines were exchanged (\(label)).", model: "seed", sourceLevel: 0))
                    }
                    i += 2
                }
                await pipeline.memoryContext.refresh()
            }
            return ["messages": pipeline.conversationHistory.count, "exchanges": pipeline.conversationHistory.filter { $0.role == .user }.count] as [String: Any]
        }

        // Appends exchanges (no reset: the break measurement stays) up to `margin` exchanges short of the step falling due, by the app's own arithmetic of 4.4
        // over what it measures now. The crossing point moves as the window grows (B is the resident prompt, k follows the measured break), so it is asked of the
        // app after every batch: each round reads the budget's numbers again (`stepNumbers`, the window as the app counts it), finds how many more exchanges
        // of the size being appended fall due, and appends half of the distance, until no more than `margin` are left.
        h.register("bg_fill") { args in
            guard let ctx = local.context else { throw HarnessError("no model loaded") }
            let margin = (args["margin"] as? Int) ?? 3
            let per = max(1, (args["messageTokens"] as? Int) ?? 90)
            // What one appended exchange adds to the window's history: its two messages' tokens as the budget counts them (`ContextBudget.messageTokens`:
            // the text, not the template's framing, which the budget carries in its own term `T`).
            let sampleU = HarnessCommandsContext.ProbeText.passage("fill user 0", tokens: per, count: { ctx.tokenCountNow($0) })
            let sampleA = HarnessCommandsContext.ProbeText.passage("fill reply 0", tokens: per, count: { ctx.tokenCountNow($0) })
            let e = ctx.tokenCountNow(sampleU) + ctx.tokenCountNow(sampleA)
            var total = 0, rounds = 0, left = 0
            while true {
                guard let n = await local.stepNumbers() else { throw HarnessError("no window to fill: run a turn first") }
                guard n.measurements != nil || n.path == .inPlace || n.path == .remote, !n.exchanges.isEmpty else { throw HarnessError("v and b are not measured yet: run a turn first") }
                let m = n.measurements ?? StepMeasurements(exchange: Double(e), readSpeed: 0, breakSeconds: 0)
                func due(_ x: [Int]) -> Bool {
                    CompactionStep.plan(path: n.path, free: n.historyRoom - x.reduce(0, +), fixed: n.fixed, exchanges: x, notes: [], StepMeasurements(exchange: Double(x.reduce(0, +)) / Double(x.count), readSpeed: m.readSpeed, breakSeconds: m.breakSeconds)).due
                }
                if due(n.exchanges) { return ["added": total, "rounds": rounds, "alreadyDue": true, "exchangeTokens": e] as [String: Any] }
                var virtual = n.exchanges, until = 0
                while !due(virtual + [e]) { virtual.append(e); until += 1; if virtual.reduce(0, +) > n.historyRoom { break } }
                left = until
                if until <= margin || rounds >= 64 { break }
                let batch = max(1, (until - margin + 1) / 2)
                var msgs: [(ConversationMessage.Role, String)] = []
                for i in 0..<batch {
                    msgs.append((.user, HarnessCommandsContext.ProbeText.passage("fill user \(total + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                    msgs.append((.assistant, HarnessCommandsContext.ProbeText.passage("fill reply \(total + i)", tokens: per, count: { ctx.tokenCountNow($0) })))
                }
                pipeline.debugAppendHistory(msgs)
                total += batch; rounds += 1
            }
            // `cross`: then on past the crossing itself, by the app's own numbers (`stepNumbers`), one exchange beyond it so a small change of what it measures
            // does not put the step back out of reach; the app then starts the step in the break, from its own arithmetic. Needed when the turns that follow
            // grow the window by less than an appended exchange does.
            if (args["cross"] as? Bool) == true {
                var extra = 0
                while extra < 4096, let n = await local.stepNumbers() {
                    let m = n.measurements ?? StepMeasurements(exchange: Double(e), readSpeed: 0, breakSeconds: 0)
                    let x = n.exchanges
                    let isDue = CompactionStep.plan(path: n.path, free: n.historyRoom - x.reduce(0, +), fixed: n.fixed, exchanges: x, notes: [],
                                                    StepMeasurements(exchange: Double(x.reduce(0, +)) / Double(x.count), readSpeed: m.readSpeed, breakSeconds: m.breakSeconds)).due
                    if isDue { break }
                    pipeline.debugAppendHistory([(.user, HarnessCommandsContext.ProbeText.passage("cross user \(extra)", tokens: per, count: { ctx.tokenCountNow($0) })),
                                                 (.assistant, HarnessCommandsContext.ProbeText.passage("cross reply \(extra)", tokens: per, count: { ctx.tokenCountNow($0) }))])
                    extra += 1; total += 1
                }
                pipeline.debugAppendHistory([(.user, HarnessCommandsContext.ProbeText.passage("cross user last", tokens: per, count: { ctx.tokenCountNow($0) })),
                                             (.assistant, HarnessCommandsContext.ProbeText.passage("cross reply last", tokens: per, count: { ctx.tokenCountNow($0) }))])
                total += 1
            }
            pipeline.idle.poke()   // messages the harness wrote are work for the break, as a saved turn is
            return ["added": total, "rounds": rounds, "untilDue": left, "exchangeTokens": e, "messages": pipeline.conversationHistory.count] as [String: Any]
        }

        // The text of the last prompt from token `skip` on, tokenised as the turn read it: what a turn that reused `skip` tokens read.
        h.register("bg_tail") { args in
            guard let ctx = local.context else { throw HarnessError("no model loaded") }
            let skip = (args["skip"] as? Int) ?? 0
            let prompt = local.lastPrompt
            let pieces = await ctx.pieces(of: prompt).pieces
            let tail = pieces.dropFirst(skip).reduce(into: Data()) { $0.append(contentsOf: $1) }
            let text = String(decoding: tail, as: UTF8.self)
            // The mood opener is prefilled with the prompt as its own tokens when the pass offers tools (it is not in the prompt text): the turn read it too.
            let stub = LocalLlamaProvider.moodPrefillStub
            let stubTokens = (!text.hasSuffix(stub) && local.lastToolPass != nil) ? ctx.tokenCountNow(stub) : 0   // a pass with tools prefilled it
            return ["tail": text, "tokens": max(0, pieces.count - skip), "promptTokens": pieces.count, "prefilledOpenerTokens": stubTokens] as [String: Any]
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
