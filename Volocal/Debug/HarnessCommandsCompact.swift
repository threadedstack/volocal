#if DEBUG
import Foundation

/// C04 harness (context plan 4.2, 4.3): `memory_state` reads the memory block the prompts carry and the notes behind it, `compact_now` writes the
/// notes a step needs and starts the step.
@MainActor
enum HarnessCommandsCompact {
    static func blockJSON(_ part: MemoryPart?, count: (String) -> Int, timeZone: TimeZone = .current) -> [String: Any] {
        guard let part else { return ["shown": false] }
        let b = part.block
        return [
            "shown": !b.isEmpty, "text": b.text, "tokens": part.tokens, "firstVerbatimSeq": part.firstVerbatimSeq.map { $0 as Any } ?? NSNull(),
            "cutEntries": b.cutEntries, "cutFacts": b.cutFacts,
            "entries": b.entries.map { ["id": $0.id.uuidString, "level": $0.level.rawValue, "first": $0.firstSeq, "last": $0.lastSeq, "tokens": count(MemoryBlock.line($0, timeZone: b.timeZone) + "\n"), "text": $0.text] as [String: Any] },
            "facts": b.facts.map { ["id": $0.id.uuidString, "source": $0.sourceSeq, "tokens": count("- \($0.text)\n"), "text": $0.text] as [String: Any] },
        ]
    }

    /// How many times `needle` appears in `text`.
    static func occurrences(_ needle: String, in text: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        return text.components(separatedBy: needle).count - 1
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let local = pipeline.llmManager.local

        // The memory the prompts carry now: the local prompt's block and the remote request's, each note's and fact's size, what is saved, the budget's
        // `mem`, and, with `find`, how often a text appears in the memory block, in the recall blocks and in the raw turns of the last local prompt.
        h.register("memory_state") { args in
            let count = local.tokenCounter
            let ctx = pipeline.memoryContext
            var out: [String: Any] = [
                "autoCompact": ctx.enabled, "version": ctx.version, "notes": ctx.entries.filter { $0.level == .note }.count,
                "summaries": ctx.entries.filter { $0.level != .note }.count, "facts": ctx.facts.count, "coveredThrough": ctx.coveredThrough,
                "local": blockJSON(local.memoryPart, count: count), "remote": blockJSON(pipeline.llmManager.remoteCut.memory, count: count),
                "noteJob": (pipeline.idle.jobs.compactMap { $0 as? NoteJob }.first)?.json ?? NSNull(),
                "noteTexts": ctx.entries.filter { $0.level == .note }.map { ["first": $0.firstSeq, "last": $0.lastSeq, "text": $0.text, "model": $0.model ?? NSNull()] as [String: Any] },
                "factTexts": ctx.facts.map(\.text),
                "noteTokens": ctx.entries.map { ["id": $0.id.uuidString, "level": $0.level.rawValue, "first": $0.firstSeq, "last": $0.lastSeq, "tokens": count($0.text)] as [String: Any] },
                "historyStart": local.historyStart, "nCtx": local.contextTokens,
            ]
            // What a note request may take in the writer of a path (`route`: local | remote): the room the memory-writing rules are sized for.
            let writers = pipeline.noteWriters(answeredBy: args["route"] as? String)
            out["noteCapacity"] = (await writers.first?.promptCapacity()).map { $0 as Any } ?? NSNull()
            let budget = await pipeline.llmManager.budgetReport().budget
            out["mem"] = budget.memory; out["budget"] = budget.json
            // The newest exchange (from the last user message to the end), the terms the lookup check sets the window from (4.14 of the lookup in the plan).
            let msgs = pipeline.conversationHistory.chatMessages
            if let u = msgs.lastIndex(where: { $0.role == .user }) { out["newestExchange"] = msgs[u...].reduce(0) { $0 + count($1.content) } }
            if let first = pipeline.conversationHistory.first { out["firstMessageSeq"] = first.seq.map { $0 as Any } ?? NSNull() }
            // The block the next prompt would carry, read from what is saved now for the live window at the loaded size (before any question is asked).
            if (args["preview"] as? Bool) == true, local.memory?.enabled == true {
                let conv = pipeline.conversationHistory.chatMessages
                let counts = conv.map { count($0.content) }
                let roomBase = budget.window - budget.system - budget.rules - budget.tools - budget.reply - budget.template
                let newest = conv.lastIndex(where: { $0.role == .user }).map { counts[$0...].reduce(0, +) } ?? 0
                let rules = Array(local.alwaysRuleTexts.prefix(local.ruleSelection(window: budget.window)))
                let cost = local.memoryCost(persona: local.persona, rules: rules, tools: local.promptTools.map(\.forLocal), count: local.tokenCounter)
                let settled = local.settleMemory(conversation: conv, counts: counts, hint: 0, protectFrom: nil, roomBase: roomBase, newest: newest, snapshot: nil, cost: cost)
                out["preview"] = blockJSON(settled.part, count: count).merging(["windowStart": settled.start]) { a, _ in a }
            }
            if let needle = args["find"] as? String {
                let prompt = local.lastPrompt
                let memory = local.memoryPart?.block.text ?? ""
                let recall = pipeline.conversationHistory.compactMap(\.recall).joined(separator: "\n")
                let total = occurrences(needle, in: prompt)
                let inMemory = occurrences(needle, in: memory), inRecall = occurrences(needle, in: recall)
                out["find"] = ["prompt": total, "memoryBlock": inMemory, "recallBlocks": inRecall, "rawTurns": max(0, total - inMemory - inRecall)] as [String: Any]
            }
            return out
        }

        // Writes the notes the next step needs (every exchange of the window but the newest, 4.4) and starts the step: a build that is swapped in
        // on a model with a proven mechanism, the next request's step on the remote path, and for a model with none the loss of the cells, so the next
        // reply reads the step-form prompt. Waits inside the app for the notes (`wait` seconds, default 120); the step itself happens at the next
        // turn or in the breaks.
        h.register("compact_now") { args in
            let timeout = (args["wait"] as? Double) ?? Double((args["wait"] as? Int) ?? 120)
            let t0 = Date()
            let users = pipeline.conversationHistory.indices.filter { pipeline.conversationHistory[$0].role == .user }
            guard users.count >= 2 else { throw HarnessError("the window holds fewer than two exchanges") }
            var lastSeqs: [Int64?] = []
            for (i, u) in users.enumerated() { lastSeqs.append(pipeline.conversationHistory[(i + 1 < users.count ? users[i + 1] : pipeline.conversationHistory.count) - 1].seq) }
            let needed = lastSeqs.dropLast().compactMap { $0 }.max() ?? 0
            @MainActor func covered() async -> Bool { await pipeline.memoryContext.refresh(); return pipeline.memoryContext.coveredThrough >= needed }
            while Date().timeIntervalSince(t0) < timeout, !(await covered()) {
                pipeline.idle.poke()
                try await Task.sleep(for: .milliseconds(250))
            }
            let reached = await covered(), through = pipeline.memoryContext.coveredThrough
            guard reached else { throw HarnessError("the notes for the step did not complete in \(timeout) s (covered through \(through), needed \(needed))") }
            let remote = SettingsStore.shared.llm.mode != .localOnly
            var how = "none"
            if remote {
                // The step is taken now, not at the next request: the block is rebuilt with the step committed (nothing is sent), so a probe right after reads it.
                pipeline.llmManager.remoteCut.stepNow = true
                _ = await pipeline.llmManager.cutForRemote(pipeline.conversationHistory.chatMessages)
                how = "remote step committed"
            }
            if !remote || local.isReady {
                if local.background.mechanism != nil {
                    let swaps = local.background.swaps + local.background.inPlaceRewrites
                    local.background.forcedLeaving = users.count - 1
                    pipeline.idle.poke()
                    while Date().timeIntervalSince(t0) < timeout, local.background.swaps + local.background.inPlaceRewrites == swaps {
                        pipeline.idle.poke(); try await Task.sleep(for: .milliseconds(200))
                    }
                    how = remote ? "remote step committed and local build" : "build"
                } else if !remote {
                    await local.context?.invalidateKV()
                    how = "cells lost: the next reply reads the step-form prompt"
                }
            }
            return ["how": how, "exchanges": users.count, "coveredThrough": pipeline.memoryContext.coveredThrough, "needed": needed,
                    "waitedMs": Date().timeIntervalSince(t0) * 1000] as [String: Any]
        }
    }
}
#endif
