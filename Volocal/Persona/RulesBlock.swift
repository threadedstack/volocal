import Foundation

/// The wording the app puts around the user's always-rules (context plan 4.13). New prompt text, written here and nowhere else.
/// The rules themselves are the user's text: the marker strip (`PromptComposer.sanitizePersona`) and the trimming of surrounding
/// whitespace are the only things done to it, and it is not reordered, shortened or rewrapped inside.
enum RulesBlock {
    /// The line in front of the rules.
    static let lead = "Always follow these rules:"
    /// Between the lead and the rules, and between two rules.
    static let separator = "\n\n"

    /// How many of `rules`, in list order and whole, go into a prompt: the longest prefix for which `fits` holds. A rule that does not
    /// fit is left out whole (never cut) and so is every rule after it, so the list order is the priority. Nothing is typed in: `fits`
    /// is the caller's measurement of the window.
    static func prefixCount(_ rules: [String], fits: ([String]) -> Bool) -> Int {
        var used = 0
        while used < rules.count, fits(Array(rules[0...used])) { used += 1 }
        return used
    }

    /// The block for the rules in list order, or "" when there are none (the prompt is then byte-identical to a prompt without rules).
    static func render(_ rules: [String]) -> String {
        rules.isEmpty ? "" : lead + separator + rules.joined(separator: separator)
    }
}
