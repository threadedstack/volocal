import Foundation

/// The wording the app puts around the user's always-rules (context plan 4.13). New prompt text, written here and nowhere else.
/// The rules themselves are the user's text: the marker strip (`PromptComposer.sanitizePersona`) and the trimming of surrounding
/// whitespace are the only things done to it, and it is not reordered, shortened or rewrapped inside.
enum RulesBlock {
    /// The line in front of the rules.
    static let lead = "Always follow these rules:"
    /// Between the lead and the rules, and between two rules.
    static let separator = "\n\n"

    /// The rules as they follow the persona, with their separator, or "" when there are none.
    static func part(_ rules: [String]) -> String { rules.isEmpty ? "" : PromptComposer.separator + render(rules) }

    /// THE selection: how many of `rules`, in list order and whole, a prompt carries. `system` builds the system block around a persona
    /// and a rules part; `allowed` is what the block may take of the window (the window less the reply reserve, the tools and the
    /// template). The persona is first cut as it is with no rules (`PromptFitter.keptPersona`); then the rules go in while the block
    /// still fits. A rule that does not fit is left out whole (never cut), and so is every rule after it, so the list order is the
    /// priority. The fitter's input, the budget (`rul`), the editor, the harness and the remote request all use this one function.
    static func select(_ rules: [String], persona: String, allowed: Int, count: (String) -> Int, system: (_ persona: String, _ rulesPart: String) -> String) -> Int {
        guard !rules.isEmpty else { return 0 }
        let kept = PromptFitter.keptPersona(persona, allowed: allowed, count: count) { system($0, "") }.persona
        var used = 0
        while used < rules.count, count(system(kept, part(Array(rules[0...used])))) <= allowed { used += 1 }
        return used
    }

    /// The block for the rules in list order, or "" when there are none (the prompt is then byte-identical to a prompt without rules).
    static func render(_ rules: [String]) -> String {
        rules.isEmpty ? "" : lead + separator + rules.joined(separator: separator)
    }
}
