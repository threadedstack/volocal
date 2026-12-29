#if DEBUG
import Foundation

/// C03 harness: `budget_state` reads the live budget (context plan 4.1) with the facts the checks compare it to.
@MainActor
enum HarnessCommandsBudget {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // The budget of the path that answers, its terms, `H = n - sys - rul - tools - mem - rec - R - T`, the window's source,
        // what the last turn tokenised, and the saved rows' token counts (`rows`: how many of the newest rows to list).
        h.register("budget_state") { args in
            let llm = pipeline.llmManager
            var out = (await llm.budgetReport(refresh: (args["refresh"] as? Bool) == true)).json
            let counts = llm.local.lastMessageCounts
            out["lastTurn"] = ["tokenized": counts.tokenized, "cached": counts.cached] as [String: Any]
            out["tokenizer"] = llm.local.tokenizerID ?? NSNull()
            let history = pipeline.conversationHistory
            // The image tokens the last prompt counted (h holds them at the cost measured when the prompt was built, with the projector loaded).
            out["history"] = ["imageTokens": llm.local.lastBudgetCapture?.imageTokens ?? 0, "messages": history.count, "counted": history.filter { $0.tokens != nil }.count,
                                "tokens": history.reduce(0) { $0 + ($1.tokens ?? 0) }]
            out["reserve"] = ["maxTokens": llm.local.sampling.maxTokens, "thinkBudget": llm.local.sampling.thinkBudget, "thinking": llm.local.thinking.rawValue]
            if let n = args["rows"] as? Int, n > 0, let recorder = pipeline.timeline {
                await recorder.flush()
                let rows = (try? await recorder.store.lastTurns(limit: n)) ?? []
                out["rows"] = rows.map { ["seq": $0.seq, "role": $0.role.rawValue, "tokens": $0.meta.tokens ?? NSNull(), "tokenizer": $0.meta.tokenizer ?? NSNull()] as [String: Any] }
            }
            return out
        }

        // The user-override size at which a scenario fits, from the budget's own terms: `D = n - H` (the system block, the tool block, the reply
        // reserve and the template, which do not depend on n), plus what the scenario puts in the window: the seeded messages, each of the `asks` and
        // the reply setting's tokens for its answer, each at the template's framing per message, and the picture at the cost the fitter assumes
        // for one (`LlamaContext.imageFallbackTokens`). Rounded up to the multiples llama pads a context to.
        h.register("window_size") { args in
            guard let ctx = pipeline.llmManager.local.context else { throw HarnessError("no model loaded") }
            let local = pipeline.llmManager.local
            let per = await local.perMessageTemplateTokens() ?? 0
            let report = await pipeline.llmManager.budgetReport()
            let d = report.budget.window - report.budget.historyRoom
            var need = 0
            for m in (args["messages"] as? [[String: Any]]) ?? [] { need += await ctx.tokenCount((m["text"] as? String) ?? "") + per }
            let asks = (args["asks"] as? [String]) ?? []
            for a in asks { need += await ctx.tokenCount(a) + per + local.sampling.maxTokens + per }
            if (args["picture"] as? Bool) == true { need += LlamaContext.imageFallbackTokens }
            let g = ContextSizing.granularity
            return ["n": (d + need + g - 1) / g * g, "D": d, "need": need, "perMessage": per] as [String: Any]
        }

        // Fills the window with exchanges of the seeded wording (`seed_history`'s: "Question i: ..." / "Fact i: ...") until `turns` more of them
        // would still fit, measured: one exchange costs its two messages' tokens and the template's framing for each. No turn is taken to learn it.
        h.register("window_fill") { args in
            guard let ctx = pipeline.llmManager.local.context else { throw HarnessError("no model loaded") }
            let local = pipeline.llmManager.local
            let turns = (args["turns"] as? Int) ?? 0
            let per = await local.perMessageTemplateTokens() ?? 0
            let room = await pipeline.llmManager.budgetReport().budget.historyRoom
            func texts(_ i: Int) -> (String, String) {
                ("Question \(i): tell me one small fact about the number \(i * 7 + 3), in plain words, please.",
                 "[mood:happy:2] Fact \(i): the number \(i * 7 + 3) is a number you can count to, and that is all I will say about it.")
            }
            func cost(_ i: Int) async -> Int { let (u, a) = texts(i); let tu = await ctx.tokenCount(u), ta = await ctx.tokenCount(a); return tu + ta + 2 * per }
            let each = await cost(0)
            var used = 0, n = 0
            // The turns that follow: each asks and is answered at the reply setting's length, at the cost of one exchange of this wording.
            let reserve = turns * (each + local.sampling.maxTokens)
            while true { let c = await cost(n); if used + c + reserve > room { break }; used += c; n += 1 }
            var msgs: [(ConversationMessage.Role, String)] = []
            for i in 0..<n { let (u, a) = texts(i); msgs.append((.user, u)); msgs.append((.assistant, a)) }
            pipeline.debugSeedHistory(msgs)
            return ["exchanges": n, "exchangeTokens": each, "room": room, "tokens": used] as [String: Any]
        }
    }
}
#endif
