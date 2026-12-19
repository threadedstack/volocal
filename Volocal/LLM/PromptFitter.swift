import Foundation

/// Fits a chat prompt into the context window (A01). Pure logic over an injected token counter so it is
/// unit-testable with a fake tokenizer and runs with the real one on device.
///
/// Rules (plan A01 + R2 "oversized system prompt fails soft"):
/// 1. The prompt must fit in `budget` tokens (`n_ctx - maxTokens`).
/// 2. Oldest history turns are dropped first; the newest turn is always kept.
/// 3. The system prompt is never dropped. If it is too large it is truncated at the END OF THE PERSONA
///    text (`persona` is cut; `protectedSuffix`, the mood instruction the composer places last, is kept
///    verbatim), leaving room for the newest turn.
/// 4. If the newest turn alone still does not fit, its body is cut from the front (the tail is kept).
enum PromptFitter {
    struct Turn: Equatable {
        var head: String   // e.g. "<|im_start|>user\n"
        var body: String
        var tail: String   // e.g. "<|im_end|>\n"
        var text: String { head + body + tail }
    }

    struct Input {
        var systemHead: String
        var persona: String
        var protectedSuffix: String
        var systemTail: String
        var turns: [Turn]            // oldest ... newest
        var generationPrefix: String // e.g. "<|im_start|>assistant\n"
    }

    struct Output: Equatable {
        var prompt: String
        var tokens: Int
        var droppedTurns: Int
        var personaTruncated: Bool
        var newestTurnTruncated: Bool
        var suffixTruncated = false
        /// What survived fitting, so a template can re-render the final prompt (A04): the (possibly cut)
        /// persona and suffix, and the kept turns (oldest dropped, newest possibly cut).
        var persona = ""
        var suffix = ""
        var turns: [Turn] = []
    }

    static func fit(_ input: Input, budget: Int, count: (String) -> Int) -> Output {
        var suffix = input.protectedSuffix
        var suffixTruncated = false
        func system(_ persona: String) -> String {
            input.systemHead + persona + suffix + input.systemTail
        }
        var turns = input.turns
        var newestTruncated = false

        // Reserve room for the newest turn (at most half the budget) before sizing the system prompt.
        let prefixTokens = count(input.generationPrefix)
        let newestTokens = turns.last.map { count($0.text) } ?? 0
        let reserve = min(newestTokens + prefixTokens, budget / 2)
        let systemAllowed = max(budget - reserve, budget / 2)

        var persona = input.persona
        var personaTruncated = false
        if count(system(persona)) > systemAllowed {
            personaTruncated = true
            // Largest persona prefix (in Characters) whose system prompt fits.
            let chars = Array(persona)
            var lo = 0, hi = chars.count
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if count(system(String(chars[0..<mid]))) <= systemAllowed { lo = mid } else { hi = mid - 1 }
            }
            persona = String(chars[0..<lo])
        }
        // Last resort: even with no persona the system prompt does not fit (oversized mood instruction or tiny
        // budget). Keep the END of the suffix (the final instruction) so the prompt is never over budget.
        if persona.isEmpty && count(system("")) > systemAllowed {
            suffixTruncated = true
            let chars = Array(suffix)
            var lo = 0, hi = chars.count
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                suffix = String(chars[(chars.count - mid)...])
                if count(system("")) <= systemAllowed { lo = mid } else { hi = mid - 1 }
            }
            suffix = String(chars[(chars.count - lo)...])
        }
        let systemText = system(persona)
        let systemTokens = count(systemText)

        // Drop oldest turns until everything fits; keep at least the newest.
        var tokens = turns.map { count($0.text) }
        var dropped = 0
        func total() -> Int { systemTokens + tokens.reduce(0, +) + prefixTokens }
        while turns.count > 1 && total() > budget {
            turns.removeFirst(); tokens.removeFirst(); dropped += 1
        }

        // Newest turn still too big: keep the tail of its body.
        if var last = turns.last, total() > budget {
            let room = max(1, budget - systemTokens - prefixTokens - count(last.head) - count(last.tail))
            let chars = Array(last.body)
            var lo = 0, hi = chars.count   // number of trailing chars kept
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if count(String(chars[(chars.count - mid)...])) <= room { lo = mid } else { hi = mid - 1 }
            }
            last.body = String(chars[(chars.count - lo)...])
            turns[turns.count - 1] = last
            tokens[tokens.count - 1] = count(last.text)
            newestTruncated = true
        }

        let prompt = systemText + turns.map(\.text).joined() + input.generationPrefix
        return Output(prompt: prompt, tokens: total(), droppedTurns: dropped,
                      personaTruncated: personaTruncated, newestTurnTruncated: newestTruncated,
                      suffixTruncated: suffixTruncated, persona: persona, suffix: suffix, turns: turns)
    }
}
