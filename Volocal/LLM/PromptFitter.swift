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
        /// Tokens of the images this turn carries (V02); 0 for a text turn or once the images were collapsed.
        var imageTokens = 0
        /// The user turn this entry belongs to (a user turn, its tool steps and its reply share one id): whole groups
        /// are dropped, never a user entry apart from its tool steps. nil = a turn on its own.
        var group: Int? = nil
        /// Tool step (an assistant entry with calls and its result entries share one id), nil for ordinary turns:
        /// a step is dropped whole, never results without their call.
        var step: Int? = nil
        /// Index of the history message this turn came from (the fitter may drop turns from the middle).
        var source = 0
        /// Text counted toward the size but not part of the body (the rendered tool calls of a step).
        var sizeExtra = ""
        var text: String { head + body + tail }
    }

    struct Input {
        var systemHead: String
        var persona: String
        /// The always-rules the prompt carries, in list order, as `RulesBlock.select` chose them for this window. The fitter puts them in
        /// whole after the persona; the persona is cut exactly as it is without rules, and the instruction is never cut because of them.
        var ruleTexts: [String] = []
        /// The memory block with its separator (`MemoryBlock.part`), or "" with none: after the rules, before the instruction. The assembler
        /// has sized it to the window already; the fitter cuts it (oldest lines first) only before it cuts the persona or the newest turn.
        var memory: String = ""
        var protectedSuffix: String
        var systemTail: String
        var turns: [Turn]            // oldest ... newest
        /// Index of the newest turn carrying images: turns before it are dropped first, its images last.
        var protectedFrom: Int? = nil
        var generationPrefix: String // e.g. "<|im_start|>assistant\n"
    }

    struct Output: Equatable {
        var prompt: String
        var tokens: Int
        var droppedTurns: Int
        var personaTruncated: Bool
        var newestTurnTruncated: Bool
        var suffixTruncated = false
        /// The images of the kept turns did not fit and were collapsed to text (`turns[i].imageTokens == 0`).
        var imagesCollapsed = false
        /// What survived fitting, so a template can re-render the final prompt (A04): the (possibly cut)
        /// persona and suffix, and the kept turns (oldest dropped, newest possibly cut).
        var persona = ""
        var suffix = ""
        /// The always-rules in the prompt (with their separator, or "") and how many of the input's rules that is.
        var rules = ""
        var rulesUsed = 0
        /// The memory block in the prompt (with its separator, or "") after any cut.
        var memory = ""
        var turns: [Turn] = []
    }

    /// The persona as the fitter keeps it: whole when the system block fits `allowed`, else the longest prefix (in Characters) whose
    /// system block fits. `system` builds the block around a persona (with no rules: the rules never take room from the persona).
    static func keptPersona(_ persona: String, allowed: Int, count: (String) -> Int, system: (String) -> String) -> (persona: String, truncated: Bool) {
        guard count(system(persona)) > allowed else { return (persona, false) }
        let chars = Array(persona)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if count(system(String(chars[0..<mid]))) <= allowed { lo = mid } else { hi = mid - 1 }
        }
        return (String(chars[0..<lo]), true)
    }

    static func fit(_ input: Input, budget: Int, count: (String) -> Int) -> Output {
        var suffix = input.protectedSuffix
        var suffixTruncated = false
        var rulesPart = ""
        var memoryPart = ""
        func system(_ persona: String) -> String {
            input.systemHead + persona + rulesPart + memoryPart + suffix + input.systemTail
        }
        var turns = input.turns
        var newestTruncated = false

        // Reserve room for the newest turn (at most half the budget) before sizing the system prompt.
        let prefixTokens = count(input.generationPrefix)
        func cost(_ t: Turn) -> Int { count(t.text) + t.imageTokens + (t.sizeExtra.isEmpty ? 0 : count(t.sizeExtra)) }
        let newestTokens = turns.last.map(cost) ?? 0
        let reserve = min(newestTokens + prefixTokens, budget / 2)
        let systemAllowed = max(budget - reserve, budget / 2)

        // The persona is cut as it is with no rules (the rules are added after, whole: they never cost the persona anything).
        let (persona, personaTruncated) = keptPersona(input.persona, allowed: systemAllowed, count: count, system: system)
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
        rulesPart = RulesBlock.part(input.ruleTexts)
        memoryPart = input.memory
        var systemText = system(persona)
        var systemTokens = count(systemText)

        // Drop oldest turns until everything fits; keep at least the newest.
        var tokens = turns.map(cost)
        var dropped = 0
        func total() -> Int { systemTokens + tokens.reduce(0, +) + prefixTokens }
        // Whole groups go, oldest first; the newest group is never dropped as a whole.
        func dropOldest(upTo limit: Int) {
            while turns.count > 1 && total() > budget && dropped < limit {
                guard let g = turns[0].group else { turns.removeFirst(); tokens.removeFirst(); dropped += 1; continue }
                let n = turns.prefix { $0.group == g }.count
                guard n < turns.count, dropped + n <= limit else { break }
                turns.removeFirst(n); tokens.removeFirst(n); dropped += n
            }
            dropOldestStep(upTo: limit)
        }
        // The newest group alone is still too big: its oldest tool step goes (call and results together), the user entry stays.
        func dropOldestStep(upTo limit: Int) {
            // Never the step holding the newest turn (its results are what the reply continues from) or a picture.
            func droppable(_ id: Int) -> Bool { id != turns.last?.step && !turns.contains { $0.step == id && $0.imageTokens > 0 } }
            while total() > budget && dropped < limit, let s = turns.firstIndex(where: { $0.step.map(droppable) ?? false }), turns.count > 1 {
                let id = turns[s].step
                while let i = turns.firstIndex(where: { $0.step == id }) { turns.remove(at: i); tokens.remove(at: i); dropped += 1 }
            }
        }
        dropOldest(upTo: input.protectedFrom ?? Int.max)
        // Still over with only the newest group: the memory block gives up its oldest lines (summaries and notes, then facts) before anything else.
        func cutMemory() {
            while total() > budget, let shorter = MemoryBlock.droppingOldestLine(of: memoryPart) {
                memoryPart = shorter
                systemText = system(persona); systemTokens = count(systemText)
            }
        }
        cutMemory()
        var imagesCollapsed = false
        if total() > budget, turns.contains(where: { $0.imageTokens > 0 }) {
            // Only the protected image turn (and newer) is left and still too big: its images become text.
            for i in turns.indices where turns[i].imageTokens > 0 {
                turns[i].imageTokens = 0
                turns[i].body = "(camera image) " + turns[i].body
                tokens[i] = cost(turns[i])
            }
            imagesCollapsed = true
            dropOldest(upTo: Int.max)
            cutMemory()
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
            tokens[tokens.count - 1] = cost(last)
            newestTruncated = true
        }

        let prompt = systemText + turns.map(\.text).joined() + input.generationPrefix
        return Output(prompt: prompt, tokens: total(), droppedTurns: dropped,
                      personaTruncated: personaTruncated, newestTurnTruncated: newestTruncated,
                      suffixTruncated: suffixTruncated, imagesCollapsed: imagesCollapsed, persona: persona, suffix: suffix, rules: rulesPart, rulesUsed: input.ruleTexts.count, memory: memoryPart, turns: turns)
    }
}
