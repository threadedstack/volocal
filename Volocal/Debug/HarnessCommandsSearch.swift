#if DEBUG
import Foundation
import QuartzCore
import UIKit

/// T02/T03/T04 harness commands: `memory_search`, `memory_tool_run`, `memory_tool_bounds`, `recall_probe`, `embed_probe`, `embed_backlog`, `embed_model`, `set_low_power`,
/// `idle_state`, and the `idle` and `search` state sections.
@MainActor
enum HarnessCommandsSearch {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let rec = TimelineRecorder.shared
        let model = EmbedderModel.shared
        let embedder = MemoryEmbedder.shared

        func job() -> EmbeddingJob? { pipeline.idle.jobs.compactMap { $0 as? EmbeddingJob }.first }

        func turnJSON(_ t: TimelineTurn) -> [String: Any] {
            ["seq": t.seq, "id": t.id.uuidString, "ts": t.ts.timeIntervalSince1970, "speaker": t.role.rawValue, "text": t.text]
        }

        func stateJSON() async -> [String: Any] {
            await rec.flush()
            return ["model": model.snapshot, "embedder": await embedder.snapshot, "idle": pipeline.idle.json,
                    "job": job()?.json ?? [:], "power": PowerMonitor.shared.json, "playing": pipeline.sharedAudio.isSpeaking,
                    "vectors": await rec.store.vectorCount(model: EmbedderModel.modelID),
                    "backlog": await rec.store.vectorBacklog(model: EmbedderModel.modelID),
                    "footprintMB": MemoryBudget.mb(MemoryBudget.footprint()), "ceilingMB": MemoryBudget.mb(MemoryBudget.ceiling())]
        }

        // memory_search {query, from?, to?, limit?, mode?: hybrid|text|vector, excludeLive?: Bool, newestSeq?: Int}: the
        // search the recall tool and automatic recall use. `from`/`to` are seconds since 1970. `newestSeq` names the
        // saved user turn the query is: its vector is then written now instead of in a break.
        h.register("memory_search") { args in
            guard let query = args["query"] as? String else { throw HarnessError("missing query") }
            await rec.flush()
            let mode: TimelineSearch.Mode
            switch args["mode"] as? String {
            case "text": mode = .text
            case "vector": mode = .vector
            default: mode = .hybrid
            }
            let from = (args["from"] as? Double).map { Date(timeIntervalSince1970: $0) }
            let to = (args["to"] as? Double).map { Date(timeIntervalSince1970: $0) }
            let excluding = (args["excludeLive"] as? Bool) == true ? pipeline.searchExclusions : []
            let t0 = CACurrentMediaTime()
            var newest: TimelineTurn?
            if let seq = args["newestSeq"] as? Int { newest = try await rec.store.turn(seq: Int64(seq)) }
            let out = await TimelineSearch.live.search(query, from: from, to: to, limit: args["limit"] as? Int, excluding: excluding, mode: mode, newest: newest)
            let hits: [[String: Any]] = out.hits.map { hit in
                var d = turnJSON(hit.turn)
                d["score"] = hit.score
                if let r = hit.textRank { d["textRank"] = r }
                if let r = hit.vectorRank { d["vectorRank"] = r }
                if let c = hit.cosine { d["cosine"] = Double(c) }
                if let n = hit.neighbour { d["neighbour"] = turnJSON(n) }
                return d
            }
            return ["hits": hits, "usedVectors": out.usedVectors, "textCandidates": out.textCandidates, "vectorCandidates": out.vectorCandidates,
                    "vectorsScanned": out.vectorsScanned, "textMs": out.textMs, "embedMs": out.embedMs, "scanMs": out.scanMs,
                    "totalMs": (CACurrentMediaTime() - t0) * 1000, "fts": SearchQuery.fts(query) ?? NSNull(),
                    "excluded": excluding.map { [$0.lowerBound, $0.upperBound] }] as [String: Any]
        }

        // memory_tool_run {query, from?, to?, limit?}: one `search_memory` call through the tool loop, as the model's call would
        // run (the live window left out, the budget bounds on). `from` / `to` are dates like "2026-12-02". Returns the result's kind,
        // text, its size in characters and tokens, and the bound in force (nil = none).
        h.register("memory_tool_run") { args in
            await rec.flush()
            let call = ToolCall(name: pipeline.memoryTool.name, args: args.keys.sorted().compactMap { key in
                switch args[key] {
                case let v as String: return ToolArg(key: key, value: .string(v))
                case let v as Int: return ToolArg(key: key, value: .int(v))
                case let v as Double: return ToolArg(key: key, value: v == v.rounded() ? .int(Int(v)) : .number(v))
                default: return nil
                }
            })
            guard let r = await pipeline.toolLoop.run([call], context: ToolContext()).first else { throw HarnessError("no result") }
            let text = r.text ?? ""
            let tokens = pipeline.llmManager.local.context?.tokenCountNow(text) ?? RecallBlock.estimatedTokens(text)
            return ["kind": r.kind.rawValue, "text": text, "chars": text.count, "tokens": tokens,
                    "bound": await pipeline.memoryTool.bound().map { $0 as Any } ?? NSNull()] as [String: Any]
        }

        // memory_tool_bounds: what bounds a `search_memory` result now: the measured read speed, the wait in force and the free cells (nil = not known).
        h.register("memory_tool_bounds") { _ in
            let wait = RecallCeiling.wait(user: pipeline.recallWaitSetting(), median: pipeline.recallMeasurements().delays.median)
            return ["readSpeed": pipeline.recallMeasurements().speed.tokensPerSecond.map { $0 as Any } ?? NSNull(),
                    "wait": wait.map { $0 as Any } ?? NSNull(),
                    "bound": await pipeline.memoryTool.bound().map { $0 as Any } ?? NSNull()] as [String: Any]
        }

        // embed_probe {texts?: [String], query?: Bool, load?: Bool}: embeds the texts now (loading the model when it
        // is on the device and fits) and reports time per text, the vector size and length, and the cosine of each
        // text with the first one.
        h.register("embed_probe") { args in
            if (args["load"] as? Bool) != false, !(await model.loadIfPossible()) {
                var d = await stateJSON()
                d["error"] = "the search model is not loaded"
                return d
            }
            let texts = (args["texts"] as? [String]) ?? ["The quick brown fox jumps over the lazy dog."]
            let asQuery = (args["query"] as? Bool) == true
            var ms: [Double] = [], norms: [Double] = [], cosines: [Double] = []
            var first: [Float]?
            var dims = 0
            for text in texts {
                let t0 = CACurrentMediaTime()
                let v = try await embedder.embed(text, query: asQuery)
                ms.append((CACurrentMediaTime() - t0) * 1000)
                dims = v.count
                norms.append(Double(v.reduce(0) { $0 + $1 * $1 }).squareRoot())
                if first == nil { first = v }
                cosines.append(Double(zip(first ?? v, v).reduce(Float(0)) { $0 + $1.0 * $1.1 }))
            }
            var d = await stateJSON()
            d["ms"] = ms
            d["meanMs"] = ms.isEmpty ? 0 : ms.reduce(0, +) / Double(ms.count)
            d["dims"] = dims
            d["norms"] = norms
            d["cosines"] = cosines
            return d
        }

        // embed_backlog {seed?: Int, vectors?: Int, wait?: Bool, timeout?: Double}: `seed` saves that many past turns
        // without vectors (work for the breaks); `vectors` saves that many turns with a random unit vector each (the
        // scan at scale); `wait` returns when the backlog is empty. Always reports backlog, vectors and idle state.
        h.register("embed_backlog") { args in
            guard rec.isOpen else { throw HarnessError("timeline not open") }
            let topics = ["the garden", "a road trip", "the new job", "a sourdough starter", "the marathon", "an old film", "the neighbours", "a board game",
                          "the dentist", "a broken bike", "the school play", "a thunderstorm", "the tax return", "a birthday cake", "the night train", "a lost key"]
            let verbs = ["talked about", "worried about", "laughed about", "planned", "remembered", "argued over", "forgot", "looked forward to"]
            var rng = SeededGenerator(seed: UInt64((args["rngSeed"] as? Int) ?? 7))
            func sentence(_ i: Int) -> String {
                "Entry \(i): we \(verbs[i % verbs.count]) \(topics[(i / verbs.count) % topics.count]) and then \(topics[(i * 7 + 3) % topics.count]) again."
            }
            let now = Date().timeIntervalSince1970
            var seeded = 0, withVectors = 0
            if let n = args["seed"] as? Int, n > 0 {
                let items = (0..<n).map { i in
                    (role: i % 2 == 0 ? TimelineTurn.Role.user : .assistant, text: sentence(i), ts: Date(timeIntervalSince1970: now - Double(n - i) * 60 - 86_400), vector: [Float]?.none)
                }
                _ = await rec.debugBulkSave(items, model: EmbedderModel.modelID)
                seeded = n
            }
            if let n = args["vectors"] as? Int, n > 0 {
                var done = 0
                while done < n {
                    let chunk = min(5_000, n - done)
                    let items = (0..<chunk).map { i -> (role: TimelineTurn.Role, text: String, ts: Date, vector: [Float]?) in
                        var v = (0..<EmbedderModel.dims).map { _ in Float.random(in: -1...1, using: &rng) }
                        MemoryEmbedder.normalize(&v)
                        let k = done + i
                        return (role: k % 2 == 0 ? .user : .assistant, text: "Filler row number \(k)", ts: Date(timeIntervalSince1970: now - Double(n - k) * 30 - 172_800), vector: v)
                    }
                    _ = await rec.debugBulkSave(items, model: EmbedderModel.modelID)
                    done += chunk
                }
                withVectors = n
            }
            if seeded > 0 { pipeline.idle.poke() }
            var waitedMs = 0.0
            if (args["wait"] as? Bool) == true {
                let timeout = (args["timeout"] as? Double) ?? 300
                let t0 = CACurrentMediaTime()
                pipeline.idle.poke()
                // The topic phrases of the rules are indexed by the same breaks: the wait covers them too.
                func topicsPending() async -> Bool {
                    let n = await TopicIndex.needsWork(store: rec.store, phrases: pipeline.topicPhrasesSource(), model: EmbedderModel.modelID)
                    return n.text || n.vectors
                }
                func pending() async -> Bool {
                    if await rec.store.vectorBacklog(model: EmbedderModel.modelID) > 0 { return true }
                    return await topicsPending()
                }
                while await pending() {
                    guard CACurrentMediaTime() - t0 < timeout else { throw HarnessError("timeout: backlog=\(await rec.store.vectorBacklog(model: EmbedderModel.modelID)) idle=\(pipeline.idle.json)") }
                    // Counting the backlog reads every turn, on the store the job writes through: poll slowly.
                    try await Task.sleep(for: .seconds(1))
                }
                waitedMs = (CACurrentMediaTime() - t0) * 1000
            }
            var d = await stateJSON()
            d["seeded"] = seeded
            d["seededVectors"] = withVectors
            d["waitedMs"] = waitedMs
            return d
        }

        // embed_model {action: state|download|remove|release|load|start|memoryWarning}: `memoryWarning` posts the system
        // notification, so the app's own observers run.
        h.register("embed_model") { args in
            switch (args["action"] as? String) ?? "state" {
            case "download": await model.download()
            case "remove": await model.remove()
            case "release": model.release(reason: "harness")
            case "load": await model.loadIfPossible()
            case "start": pipeline.startMemorySearch()   // the Simulator has no chat model, so boot never gets there
            case "memoryWarning":
                NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
                try await Task.sleep(for: .milliseconds(200))
            case "state": model.refresh()
            default: throw HarnessError("unknown action")
            }
            return await stateJSON()
        }

        // set_low_power {on: Bool|null}: overrides Low Power Mode as the app sees it; null returns to the system value.
        h.register("set_low_power") { args in
            PowerMonitor.shared.force(args["on"] as? Bool)
            return PowerMonitor.shared.json
        }

        h.register("idle_state") { _ in await stateJSON() }

        // inject_audio_during_job {path, timeout?}: waits until a reply is playing while an idle job runs, takes the state at that moment (`atInject`, the shape of
        // `idle_state`) and injects the audio, so a speech that starts under playback is a barge-in of that playback.
        h.register("inject_audio_during_job") { args in
            guard let rel = args["path"] as? String else { throw HarnessError("missing path") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let timeout = (args["timeout"] as? Double) ?? Double((args["timeout"] as? Int) ?? 60)
            let t0 = Date()
            while !(pipeline.sharedAudio.isSpeaking && pipeline.idle.runningJob != nil) {
                guard Date().timeIntervalSince(t0) < timeout else { throw HarnessError("no job ran while a reply was playing within \(timeout) s") }
                try await Task.sleep(for: .milliseconds(20))
            }
            let at = await stateJSON()
            var out = try await HarnessCommands.injectAudio(pipeline: pipeline, rel: rel)
            out["atInject"] = at
            return out
        }

        // idle_hold {jobs: [name]}: the idle runner skips the named jobs until the list is changed; an empty list (or none) releases them all.
        h.register("idle_hold") { args in
            pipeline.idle.debugHeld = Set((args["jobs"] as? [String]) ?? [])
            pipeline.idle.poke()
            return ["held": pipeline.idle.debugHeld.sorted()]
        }

        h.registerState("idle") { pipeline.idle.json }
        // recall_probe {text | texts: [String], survey?: 10}: what automatic recall would add for each text as the next utterance
        // (the gate's rows searched, the gap after the largest drop and the cut, the rows each rule passed, the best rows by corrected score, the
        // block and its tokens). Changes nothing.
        h.register("recall_probe") { args in
            await rec.flush()
            let survey = (args["survey"] as? Int) ?? 10
            if let texts = args["texts"] as? [String] {
                var reports: [[String: Any]] = []
                for text in texts { reports.append(await pipeline.recallReport(for: text, survey: survey, topics: await pipeline.topicRulesForTurn()).json) }
                return ["reports": reports]
            }
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            return await pipeline.recallReport(for: text, survey: survey, topics: await pipeline.topicRulesForTurn()).json
        }
        // hub_cost {rows: N, writes?: 50, dim?: 384}: the cost of the running hub sum on a scratch store of N random unit vectors: one write (a row, its
        // vector and the running sum in one transaction) and one delete, in ms, averaged over `writes`; and one recall scan (`vectorCandidates`
        // with the hub, unsorted) plus the gap decision. Touches no saved conversation.
        h.register("hub_cost") { args in
            let n = (args["rows"] as? Int) ?? 4_000, writes = (args["writes"] as? Int) ?? 50, dim = (args["dim"] as? Int) ?? 384
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("hub-cost-\(UUID().uuidString)/timeline.sqlite")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = TimelineStore(url: url)
            try await store.open()
            var rng = SystemRandomNumberGenerator()
            func randomUnit() -> [Float] {
                var v = (0..<dim).map { _ in Float.random(in: -1...1, using: &rng) }
                MemoryEmbedder.normalize(&v)
                return v
            }
            let model = "hub-cost", day = Date()
            try await store.transaction { st in
                for i in 1...n {
                    let t = TimelineTurn(seq: Int64(i), id: UUID(), ts: day, role: .user, text: "row \(i)", raw: nil, meta: TurnMeta())
                    try st.append(t)
                    try st.putVector(kind: "turn", ref: String(i), model: model, vector: randomUnit(), ts: day, seq: Int64(i))
                }
            }
            _ = try await store.hubSum(model: model, dim: dim)
            var writeMs = 0.0, deleteMs = 0.0
            for i in 1...writes {
                let seq = Int64(n + i)
                let t = TimelineTurn(seq: seq, id: UUID(), ts: day, role: .user, text: "new \(i)", raw: nil, meta: TurnMeta())
                try await store.append(t)
                let v = randomUnit()
                let t0 = CACurrentMediaTime()
                try await store.putVector(of: t, model: model, vector: v)
                writeMs += (CACurrentMediaTime() - t0) * 1000
            }
            for i in 1...writes {
                let t0 = CACurrentMediaTime()
                try await store.deleteVector(seq: Int64(n + i), model: model)
                deleteMs += (CACurrentMediaTime() - t0) * 1000
            }
            var scanMs = 0.0
            let q = randomUnit()
            for _ in 0..<5 {
                let t0 = CACurrentMediaTime()
                let hub = try await store.hubSum(model: model, dim: dim)
                let scan = try await store.vectorCandidates(model: model, query: q, from: nil, to: nil, excluding: [], hub: hub, sortedByScore: false)
                _ = RecallGate.decide(scan.ranked)
                scanMs += (CACurrentMediaTime() - t0) * 1000
            }
            let t1 = CACurrentMediaTime()
            let rebuilt = try await store.rebuildHub(model: model, dim: dim)
            let rebuildMs = (CACurrentMediaTime() - t1) * 1000
            return ["rows": n, "writeMs": writeMs / Double(writes), "deleteMs": deleteMs / Double(writes), "queryMs": scanMs / 5, "rebuildSumsMs": rebuildMs, "count": rebuilt.count] as [String: Any]
        }
        // embed_dump {rows: [String], queries: [String]}: the phone's own embeddings of the calibration rows (as stored) and queries (with the
        // search prefix), the input of `scripts/fixtures/recall-rules3.py` (env RECALL_PHONE_DUMP) that fits the cut on the phone's vectors.
        h.register("embed_dump") { args in
            guard let rows = args["rows"] as? [String], let queries = args["queries"] as? [String] else { throw HarnessError("embed_dump needs rows and queries") }
            guard embedder.loadedFlag.value else { throw HarnessError("the search model is not loaded") }
            var out: [String: [String: [Float]]] = ["rows": [:], "queries": [:]]
            for t in rows { out["rows"]![t] = try await embedder.embed(t, query: false) }
            for q in queries { out["queries"]![q] = try await embedder.embed(q, query: true) }
            return ["embedder": EmbedderModel.modelID, "rows": out["rows"]!, "queries": out["queries"]!] as [String: Any]
        }

        h.registerState("search") { ["model": model.snapshot, "job": job()?.json ?? [:]] as [String: Any] }
    }
}

/// Deterministic generator for seeded harness data (SplitMix64).
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif
