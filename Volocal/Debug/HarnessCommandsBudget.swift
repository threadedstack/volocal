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
    }
}
#endif
