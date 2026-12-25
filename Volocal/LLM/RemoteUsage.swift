import Foundation

/// The token counts a server reports in a chunk's `usage` object (OpenAI shape; llama-server sends it in the last chunk without
/// being asked). Nothing is requested: the request body is not changed to get it.
struct RemoteUsage: Equatable, Sendable {
    var promptTokens: Int?
    var completionTokens: Int?
    /// `completion_tokens_details.reasoning_tokens`; nil when the server does not report it.
    var reasoningTokens: Int?

    init(promptTokens: Int? = nil, completionTokens: Int? = nil, reasoningTokens: Int? = nil) {
        self.promptTokens = promptTokens; self.completionTokens = completionTokens; self.reasoningTokens = reasoningTokens
    }

    init?(_ usage: [String: Any]) {
        func int(_ v: Any?) -> Int? { (v as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.intValue } }
        promptTokens = int(usage["prompt_tokens"])
        completionTokens = int(usage["completion_tokens"])
        reasoningTokens = int((usage["completion_tokens_details"] as? [String: Any])?["reasoning_tokens"])
        if promptTokens == nil, completionTokens == nil { return nil }
    }
}

/// Turns a remote conversation's reported usage into per-message counts (context plan 4.1, 4.8) when no local tokenizer is loaded.
/// The reply's count is `completion_tokens` less `reasoning_tokens`; with reasoning unreported and a model that thinks, no count is
/// written (completion would include text that is not stored). A user message's count is this turn's `prompt_tokens` less the previous
/// turn's `prompt_tokens` and reply count, so it needs the previous turn: the first message of a conversation gets none. It is an
/// UPPER BOUND: the difference also holds the template's per-message tokens (role markers) that a tokenizer count of the text does not.
struct RemoteCountLedger: Equatable, Sendable {
    private var previous: (prompt: Int, reply: Int)?

    static func == (a: RemoteCountLedger, b: RemoteCountLedger) -> Bool { a.previous?.prompt == b.previous?.prompt && a.previous?.reply == b.previous?.reply }

    /// The reply's count from one turn's usage.
    static func replyTokens(_ u: RemoteUsage, thinks: Bool) -> Int? {
        guard let c = u.completionTokens else { return nil }
        if let r = u.reasoningTokens { return c - r > 0 ? c - r : nil }
        return thinks ? nil : (c > 0 ? c : nil)
    }

    /// Notes a finished plain-text turn; returns the counts of its reply and of the user message that opened it.
    mutating func note(_ u: RemoteUsage, thinks: Bool) -> (user: Int?, reply: Int?) {
        let reply = Self.replyTokens(u, thinks: thinks)
        var user: Int?
        if let prev = previous, let p = u.promptTokens, p - prev.prompt - prev.reply > 0 { user = p - prev.prompt - prev.reply }
        if let p = u.promptTokens, let reply { previous = (p, reply) } else { previous = nil }
        return (user, reply)
    }

    /// The conversation changed in a way the difference cannot follow (Reset chat, a tool step, a cut reply, a restore).
    mutating func forget() { previous = nil }
}
