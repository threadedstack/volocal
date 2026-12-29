#if DEBUG
import Foundation
import QuartzCore

/// T01 harness commands: `timeline_state`, `timeline_rows`, `timeline_seed`, `timeline_erase`, `timeline_saving`, `timeline_window`, `timeline_turn`, and the `timeline` state section.
@MainActor
enum HarnessCommandsTimeline {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let rec = TimelineRecorder.shared

        func rowJSON(_ t: TimelineTurn) -> [String: Any] {
            var d: [String: Any] = ["seq": t.seq, "id": t.id.uuidString, "ts": t.ts.timeIntervalSince1970, "role": t.role.rawValue, "text": t.text]
            if let raw = t.raw { d["raw"] = raw }
            if let v = t.meta.mood { d["mood"] = v }
            if let v = t.meta.model { d["model"] = v }
            if let v = t.meta.route { d["route"] = v }
            if t.meta.interrupted == true { d["interrupted"] = true }
            if t.meta.image == true { d["image"] = true }
            if let t = t.meta.tool { d["tool"] = t.call.name; d["toolKind"] = t.result.kind.rawValue; d["toolIndex"] = t.index }
            return d
        }

        // timeline_state: what is saved (after every queued write has landed), the SQLite build and the file's attributes.
        h.register("timeline_state") { _ in
            await rec.refreshStats()
            let store = rec.store
            let s = rec.stats
            var tables: [String: Int] = [:]
            for t in TimelineSchema.tables { tables[t] = await store.count(t) }
            var d: [String: Any] = [
                "open": rec.isOpen, "turns": s.turns, "notes": s.notes, "summaries": s.summaries, "facts": s.facts, "vectors": s.vectors,
                "bytes": s.bytesOnDisk, "nextSeq": rec.nextSeq, "writeErrors": rec.writeErrors, "tables": tables,
                "sqliteVersion": await store.sqliteVersion(), "fts5": await store.hasFTS5(), "userVersion": await store.userVersion(),
                "path": store.url.path, "statsLine": MemoryCopy.statsLine(s),
            ]
            if let first = s.firstTurn { d["firstTs"] = first.timeIntervalSince1970 }
            if let p = try? FileManager.default.attributesOfItem(atPath: store.url.path)[.protectionKey] as? FileProtectionType { d["protection"] = p.rawValue }
            if let v = try? store.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup { d["excludedFromBackup"] = v }
            return d
        }

        // timeline_rows {last?: n} | {fromSeq?: n, limit?: n}: saved rows, oldest first (markers included).
        h.register("timeline_rows") { args in
            await rec.flush()
            let rows: [TimelineTurn]
            if let n = args["last"] as? Double {
                rows = try await rec.store.lastTurns(limit: Int(n))
            } else {
                rows = try await rec.store.turns(fromSeq: Int64((args["fromSeq"] as? Double) ?? 0), limit: Int((args["limit"] as? Double) ?? 200))
            }
            return ["rows": rows.map(rowJSON), "count": rows.count] as [String: Any]
        }

        // timeline_seed {turns: [{role: user|assistant, text, daysAgo?|ts?, raw?, route?, interrupted?, vector?: [Float]}], notes?: [{from, to, text}],
        // facts?: [{text, turn}], vectorModel?, randomVectorDim?, reset?: Bool}:
        // writes dated rows (and their vectors) as past conversation. `notes` are level 1 entries over the seeded rows `from...to` (indices into
        // `turns`, both included), `facts` lines about the seeded row `turn`; with randomVectorDim their vectors are seeded too. Ends with Reset
        // chat unless reset=false, so the rows are outside the live window.
        h.register("timeline_seed") { args in
            guard rec.isOpen else { throw HarnessError("the timeline is not open") }
            guard let list = args["turns"] as? [[String: Any]] else { throw HarnessError("timeline_seed needs turns: [{role, text}]") }
            let model = (args["vectorModel"] as? String) ?? "seed"
            let randomDim = Int((args["randomVectorDim"] as? Double) ?? 0)
            var vectors: [(Int64, Date, [Float])] = []
            var first: Int64?, last: Int64?
            var seeded: [(seq: Int64, ts: Date)] = []
            for t in list {
                guard let text = t["text"] as? String, let role = t["role"] as? String, role == "user" || role == "assistant" else {
                    throw HarnessError("each turn needs role: user|assistant and text")
                }
                var ts = Date()
                if let v = t["ts"] as? Double { ts = Date(timeIntervalSince1970: v) }
                if let v = t["daysAgo"] as? Double { ts = Date().addingTimeInterval(-v * 86_400) }
                let row = role == "user" ? rec.recordUser(text, at: ts)
                    : rec.recordAssistant(text, raw: t["raw"] as? String, meta: TurnMeta(route: t["route"] as? String, interrupted: (t["interrupted"] as? Bool) == true ? true : nil), at: ts)
                guard let row else { throw HarnessError("saving is off") }
                seeded.append((row.seq, ts))
                first = first ?? row.seq
                last = row.seq
                if let v = t["vector"] as? [Double] {
                    vectors.append((row.seq, ts, v.map(Float.init)))
                } else if randomDim > 0 {
                    var v = (0..<randomDim).map { _ in Float.random(in: -1...1) }
                    let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
                    if norm > 0 { v = v.map { $0 / norm } }
                    vectors.append((row.seq, ts, v))
                }
            }
            await rec.flush()
            if !vectors.isEmpty {
                let batch = vectors
                try await rec.store.transaction { store in
                    for (seq, ts, v) in batch { try store.putVector(kind: "turn", ref: String(seq), model: model, vector: v, ts: ts, seq: seq) }
                }
            }
            var notes = 0, facts = 0
            for n in (args["notes"] as? [[String: Any]]) ?? [] {
                guard let a = (n["from"] as? Double).map(Int.init), let b = (n["to"] as? Double).map(Int.init), let text = n["text"] as? String,
                      seeded.indices.contains(a), seeded.indices.contains(b), a <= b else { throw HarnessError("each note needs from <= to (seeded row indices) and text") }
                let entry = MemoryEntry(id: UUID(), level: .note, startTs: seeded[a].ts, endTs: seeded[b].ts, firstSeq: seeded[a].seq, lastSeq: seeded[b].seq,
                                        text: text, model: "seed", sourceLevel: 0)
                if try await rec.store.putEntry(entry) { notes += 1 }
            }
            var factLines: [(text: String, sourceSeq: Int64, ts: Date)] = []
            for f in (args["facts"] as? [[String: Any]]) ?? [] {
                guard let text = f["text"] as? String, let i = (f["turn"] as? Double).map(Int.init), seeded.indices.contains(i) else { throw HarnessError("each fact needs text and turn (a seeded row index)") }
                factLines.append((text, seeded[i].seq, seeded[i].ts))
            }
            if !factLines.isEmpty { facts = try await rec.store.putFacts(factLines).count }
            if randomDim > 0, notes + facts > 0 {
                let missing = try await rec.store.entriesWithoutVector(model: model, limit: Int.max)
                try await rec.store.transaction { store in
                    for e in missing {
                        var v = (0..<randomDim).map { _ in Float.random(in: -1...1) }
                        let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
                        if norm > 0 { v = v.map { $0 / norm } }
                        try store.putEntryVector(e, model: model, vector: v)
                    }
                }
            }
            await pipeline.memoryContext.refresh()
            if (args["reset"] as? Bool) != false { pipeline.resetChat() }
            await rec.refreshStats()
            return ["ok": true, "rows": list.count, "vectors": vectors.count, "notes": notes, "facts": facts, "firstSeq": first ?? 0, "lastSeq": last ?? 0] as [String: Any]
        }

        // timeline_erase: Erase memory without the Settings control.
        h.register("timeline_erase") { _ in
            await rec.erase()
            return ["ok": true, "turns": rec.stats.turns, "history": pipeline.conversationHistory.count] as [String: Any]
        }

        // timeline_saving {on: Bool}: off = turns are not saved (the on/off first-token comparison).
        h.register("timeline_saving") { args in
            guard let on = args["on"] as? Bool else { return ["ok": true, "saving": !rec.debugSavingOff] as [String: Any] }   // no `on`: read the state
            rec.debugSavingOff = !on
            return ["ok": true, "saving": on] as [String: Any]
        }

        // timeline_window: the live conversation with each message's row identity.
        h.register("timeline_window") { _ in
            let messages = pipeline.conversationHistory.map { m -> [String: Any] in
                ["id": m.id.uuidString, "seq": m.seq.map { $0 as Any } ?? NSNull(), "role": "\(m.role)", "text": m.text, "ts": m.timestamp.timeIntervalSince1970,
                 "calls": m.toolCalls.map(\.id), "resultFor": m.toolResult?.callID ?? NSNull(),
                 "recall": m.recall ?? ""]
            }
            return ["messages": messages, "count": messages.count] as [String: Any]
        }

        // timeline_turn {text, timeout?: 60, until?: "firstToken"}: `timeout` is the stall allowance: the wait goes on while the turn advances
        // (prefill chunks, generated tokens, the reply growing, the history changing) and fails only when nothing has
        // moved for that long. One injected turn through the real LLM; returns the
        // reply, the time from the utterance to the first visible token, the route that answered, what recall did and
        // the phone model's last prompt reuse. until=firstToken returns as soon as the
        // reply has started (the barge-in step cuts it from there).
        h.register("timeline_turn") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let timeout = (args["timeout"] as? Double) ?? 60
            let stopAtFirst = (args["until"] as? String) == "firstToken"
            // The newest message before the turn: a window that is full drops from the front, so the count does not grow.
            let before = pipeline.conversationHistory.last?.id
            let t0 = CACurrentMediaTime()
            pipeline.debugInjectUtterance(text)
            var first: Double?
            var seen = (WorkProgress.value, 0, 0)
            var lastMove = t0
            while CACurrentMediaTime() - lastMove < timeout {
                let now = (WorkProgress.value, pipeline.currentResponse.count, pipeline.conversationHistory.count)
                if now != seen { seen = now; lastMove = CACurrentMediaTime() }
                if first == nil, !pipeline.currentResponse.isEmpty {
                    first = CACurrentMediaTime()
                    if stopAtFirst { return ["firstTokenMs": (CACurrentMediaTime() - t0) * 1000, "partial": pipeline.currentResponse] as [String: Any] }
                }
                let history = pipeline.conversationHistory
                if history.last?.id != before, history.last?.role == .assistant, pipeline.state == .listening || pipeline.state == .idle {
                    var out: [String: Any] = ["reply": history.last?.text ?? "", "totalMs": (CACurrentMediaTime() - t0) * 1000, "history": history.count]
                    if let first { out["firstTokenMs"] = (first - t0) * 1000 }
                    let llm = pipeline.llmManager.local
                    out["backend"] = pipeline.activeRoute
                    out["recall"] = pipeline.lastRecall?.json ?? [:]
                    // The tool steps of this turn: each call's name and what its result said (a recall-off check reads whether the fact came by the tool).
                    let steps = history.dropFirst(before.map { id in history.firstIndex { $0.id == id }.map { $0 + 1 } ?? history.count } ?? 0)   // what came after the message the turn started from
                    out["toolCalls"] = steps.flatMap { $0.toolCalls.map(\.name) }
                    out["toolResults"] = steps.compactMap { m in m.toolResult.map { ["name": $0.name, "text": $0.text ?? ""] } }
                    if let st = llm.lastPrefix {
                        out["prefix"] = ["mode": st.mode.rawValue, "reused": st.reused, "total": st.tokens, "recurrent": llm.context?.isRecurrent ?? false] as [String: Any]
                    }
                    return out
                }
                try await Task.sleep(for: .milliseconds(first == nil ? 4 : 100))
            }
            throw HarnessError("timeout: nothing advanced for \(Int(timeout)) s: history=\(pipeline.conversationHistory.count) state=\(pipeline.state)")
        }

        h.registerState("timeline") {
            ["open": rec.isOpen, "nextSeq": rec.nextSeq, "writeErrors": rec.writeErrors, "saving": !rec.debugSavingOff,
             "turns": rec.stats.turns, "autoRecall": pipeline.recallEnabled(), "recall": pipeline.lastRecall?.json ?? [:]] as [String: Any]
        }
    }
}
#endif
