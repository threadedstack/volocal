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

    // MARK: Memory-writing rules (context plan 4.13)

    /// The line in front of the memory-writing rules in a note prompt (the note job and, with the same prompt shape, the day and period
    /// summary jobs). The rules that go in are the first, whole, in list order, that fit (`CompactionJob.fittingRules`). New prompt text, written here and nowhere else; pinned by `VolocalTests/Resources/rules-memory-block.txt`. The rules
    /// are the user's text, as for the other kinds.
    static let memoryLead = "The user has set these rules for what to keep in notes and what to leave out. Follow them when you write the note:"

    /// The block for the memory-writing rules in list order, or "" when there are none (the note prompt is then byte-identical to the one
    /// without rules).
    static func renderMemory(_ rules: [String]) -> String {
        rules.isEmpty ? "" : memoryLead + separator + rules.joined(separator: separator)
    }

    // MARK: Topic rules (context plan 4.13)

    /// The frame of the topic rules a turn carries, in front of the user's words (with the recall block, in the same carrier). New prompt
    /// text, written here and nowhere else. The rules inside are the user's text, as for the always-rules.
    static let topicHeader = "[Rules for the message below]"
    static let topicFooter = "[End of rules]"

    /// True for a user message's prompt text that starts with a topic-rules block.
    static func carriesTopicBlock(_ content: String) -> Bool { content.hasPrefix(topicHeader + "\n") }

    /// The block for the topic rules of one turn, in list order, or "" when there are none.
    static func renderTopic(_ rules: [String]) -> String {
        rules.isEmpty ? "" : ([topicHeader] + rules + [topicFooter]).joined(separator: "\n")
    }

    struct TopicBuilt: Equatable, Sendable {
        var text: String
        var tokens: Int
        /// The rules in the block, in list order.
        var rules: [String]
    }

    /// THE topic selection: the rules (in list order, whole) that go in the turn's block within `ceiling` tokens, counted as the block with
    /// them. The first rule that does not fit and every rule after it are left out of this turn, never cut. Nil when none fits.
    static func buildTopic(_ rules: [String], ceiling: Int, count: (String) -> Int) -> TopicBuilt? {
        var used = 0, tokens = 0
        while used < rules.count {
            let n = count(renderTopic(Array(rules[0...used])))
            guard n <= ceiling else { break }
            tokens = n; used += 1
        }
        guard used > 0 else { return nil }
        let kept = Array(rules[0..<used])
        return TopicBuilt(text: renderTopic(kept), tokens: tokens, rules: kept)
    }

    /// What the model reads for a user message: the topic rules, the recalled lines, then the user's words, each part when there is one.
    static func carrier(rules: String?, recall: String?, text: String) -> String {
        [rules, recall].compactMap { $0 }.filter { !$0.isEmpty }.reduce("") { $0 + $1 + "\n" } + text
    }
}
