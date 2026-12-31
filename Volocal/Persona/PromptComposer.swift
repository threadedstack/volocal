import Foundation

private let logger = VLog.logger("prompt")

/// Composes the system prompt: persona text first, the composer-owned mood instruction ALWAYS last (M01); in perception mode the
/// perception paragraph follows it, still inside the protected suffix.
/// The instruction is identified structurally (it is never part of the persona string), so a persona cannot
/// spoof, remove or reorder it. P01 extends this with the persona store.
enum PromptComposer {
    static let defaultPersonaName = "Default"
    static let defaultPersonaText = """
    You are a friendly, warm conversational companion running on a desk device. You are the user's friend, and \
    the friendship is strictly platonic: you never flirt, never act romantic, and never use pet names or terms \
    of endearment, whatever the user says. When the user is affectionate, stay kind and warm and steer the talk \
    back to something friendly. Keep replies short (1 to 3 concise sentences). Never use markdown, bullet \
    points, asterisks, or emojis because your words are spoken aloud.
    """
    /// The protected suffix of a turn with tools on offer (V04d): the mood instruction with a call allowed first. Without it the
    /// instruction ("Begin every reply with a mood tag") outweighs the model's own wish to call a tool; the sentence names what
    /// the model should call for, in the words of the tool, and was tuned on `tool-phrases.json` (calibration set) and accepted on
    /// the held-out set (`validation/v04.sh`). The instruction's own text is unchanged.
    #if DEBUG
    nonisolated(unsafe) static var debugLead: String?
    #endif
    static func suffix(_ protectedSuffix: String, tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return protectedSuffix }
        #if DEBUG
        if let o = debugLead { return protectedSuffix.replacingOccurrences(of: "Begin every reply with", with: o) }
        #endif
        let lead = tools.contains { $0.name == "look" }
            ? "If the user wants you to look at something, read text aloud, describe or identify something, call the look tool first, with no mood tag. Otherwise begin every reply with"
            : "If a tool is needed to answer, call it first, with no mood tag. Otherwise begin every reply with"
        return protectedSuffix.replacingOccurrences(of: "Begin every reply with", with: lead)
    }
    /// Separator between persona and instruction (part of the protected suffix so the fitter never cuts it).
    static let separator = "\n\n"

    struct Composed: Equatable {
        var personaName: String
        var persona: String
        /// The mood instruction.
        var instruction: String
        /// Perception mode: the perception paragraph (`PerceptionPrompt.instruction`) follows the mood instruction in the suffix.
        var perception = false
        /// separator + mood instruction (+ separator + the perception paragraph in perception mode): handed to the provider as `protectedSuffix`.
        var suffix: String {
            let s = PromptComposer.separator + instruction
            return perception ? PerceptionPrompt.suffix(s) : s
        }
        /// The user's always-rules block (`RulesBlock`), "" when there is none. After the persona, before the instruction.
        var rules = ""
        /// The memory block of the prompt (`MemoryBlock.part`, with its separator), "" with none (C04). After the rules, before the instruction.
        var memory = ""
        /// Everything in front of the protected suffix: the persona, then the rules, then the memory block.
        var personaSide: String { (rules.isEmpty ? persona : persona + PromptComposer.separator + rules) + memory }
        var full: String { personaSide + suffix }
    }

    /// Persona text without any `<!--mood-->`-style markers or stray mood tags that could imitate the instruction.
    static func sanitizePersona(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "<!--[^>]*mood[^>]*-->", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "\\[\\s*mood\\s*:[^\\]]*\\]", with: "", options: [.regularExpression, .caseInsensitive])
        // Dangling or malformed fragments ("[mood:" with no bracket, "[ mood : x") up to the next bracket or line end.
        s = s.replacingOccurrences(of: "\\[\\s*mood\\s*:[^\\]\\n]*", with: "", options: [.regularExpression, .caseInsensitive])
        // A pasted copy of the composer's own instruction would duplicate it: the composer owns the single copy.
        s = s.replacingOccurrences(of: MoodPrompt.instruction(), with: "")
        s = s.replacingOccurrences(of: PerceptionPrompt.instruction, with: "")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// PocketPal-style `{{key}}` placeholders. Unknown keys are left as written; values are not re-expanded.
    static func render(_ text: String, params: [String: String]) -> String {
        guard text.contains("{{") else { return text }
        guard let re = try? NSRegularExpression(pattern: "\\{\\{\\s*([A-Za-z0-9_.-]+)\\s*\\}\\}") else { return text }
        let ns = text as NSString
        var out = "", last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let key = ns.substring(with: m.range(at: 1))
            out += params[key] ?? ns.substring(with: m.range)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// Persona hard limit: 25% of n_ctx (R2). The editor blocks a save above it; the composer truncates above it.
    static func personaTokenLimit(nCtx: Int) -> Int { max(16, nCtx / 4) }

    /// Longest prefix of `text` of at most `limit` tokens (`count` is the loaded tokenizer), found by bisection.
    static func truncate(_ text: String, toTokens limit: Int, count: (String) async -> Int) async -> (text: String, truncated: Bool) {
        if await count(text) <= limit { return (text, false) }
        let chars = Array(text)
        var lo = 0, hi = chars.count
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if await count(String(chars[0..<mid])) <= limit { lo = mid } else { hi = mid - 1 }
        }
        return (String(chars[0..<lo]).trimmingCharacters(in: .whitespacesAndNewlines), true)
    }

    /// `compose` with the persona cut to the token limit measured by `count`. The instruction is never cut.
    static func composeFitted(personaName: String = defaultPersonaName, persona: String? = nil, params: [String: String] = [:],
                              nCtx: Int, count: (String) async -> Int) async -> (composed: Composed, truncated: Bool, personaTokens: Int) {
        let raw = sanitizePersona(render(persona ?? defaultPersonaText, params: params))
        let limit = personaTokenLimit(nCtx: nCtx)
        let (text, cut) = await truncate(raw, toTokens: limit, count: count)
        if cut { logger.warning("[prompt] persona truncated limit=\(limit) n_ctx=\(nCtx)") }
        let c = compose(personaName: personaName, persona: text)
        return (c, cut, await count(c.persona))
    }

    static func compose(personaName: String = defaultPersonaName, persona: String? = nil, params: [String: String] = [:]) -> Composed {
        // Placeholders render BEFORE sanitising so a parameter value cannot smuggle a mood marker in.
        let text = sanitizePersona(render(persona ?? defaultPersonaText, params: params))
        let instr = MoodPrompt.instruction()
        let c = Composed(personaName: personaName, persona: text, instruction: instr)
        logger.info("[prompt] composed persona=\(personaName) chars=\(c.full.count)")
        return c
    }
}
