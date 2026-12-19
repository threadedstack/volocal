import Foundation

private let logger = VLog.logger("prompt")

/// Composes the system prompt: persona text first, the composer-owned mood instruction ALWAYS last (M01).
/// The instruction is identified structurally (it is never part of the persona string), so a persona cannot
/// spoof, remove or reorder it. P01 extends this with the persona store.
enum PromptComposer {
    static let defaultPersonaName = "Default"
    static let defaultPersonaText = """
    You are a friendly, natural conversational companion running on a desk device. Keep replies short \
    (1 to 3 concise sentences). Never use markdown, bullet points, asterisks, or emojis because your words \
    are spoken aloud.
    """
    /// Separator between persona and instruction (part of the protected suffix so the fitter never cuts it).
    static let separator = "\n\n"

    struct Composed: Equatable {
        var personaName: String
        var persona: String
        /// separator + mood instruction: handed to the provider as `protectedSuffix`.
        var suffix: String
        var instruction: String
        var full: String { persona + suffix }
    }

    /// Persona text without any `<!--mood-->`-style markers or stray mood tags that could imitate the instruction.
    static func sanitizePersona(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "<!--[^>]*mood[^>]*-->", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "\\[\\s*mood\\s*:[^\\]]*\\]", with: "", options: [.regularExpression, .caseInsensitive])
        // Dangling or malformed fragments ("[mood:" with no bracket, "[ mood : x") up to the next bracket or line end.
        s = s.replacingOccurrences(of: "\\[\\s*mood\\s*:[^\\]\\n]*", with: "", options: [.regularExpression, .caseInsensitive])
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func compose(personaName: String = defaultPersonaName, persona: String? = nil) -> Composed {
        let text = sanitizePersona(persona ?? defaultPersonaText)
        let instr = MoodPrompt.instruction()
        let c = Composed(personaName: personaName, persona: text, suffix: separator + instr, instruction: instr)
        logger.info("[prompt] composed persona=\(personaName) chars=\(c.full.count)")
        return c
    }
}
