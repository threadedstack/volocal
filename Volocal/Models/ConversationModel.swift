import Foundation

struct ConversationMessage: Identifiable {
    let id = UUID()
    let role: Role
    /// What the UI and TTS show: no mood tags.
    let text: String
    /// What the LLM prompt re-reads (canonical `[mood:x:n]` tags kept) so tag compliance does not decay; nil = same as `text`.
    var rawText: String? = nil
    let timestamp = Date()

    enum Role {
        case user
        case assistant
    }
}

extension Array where Element == ConversationMessage {
    /// Appends a user message; when the previous entry is also a user message (its turn was interrupted before
    /// any reply), merges the two so the history keeps strictly alternating roles.
    mutating func appendUserMessage(_ text: String) {
        if let last = self.last, last.role == .user {
            removeLast()
            append(ConversationMessage(role: .user, text: last.text + " " + text))
        } else {
            append(ConversationMessage(role: .user, text: text))
        }
    }
}
