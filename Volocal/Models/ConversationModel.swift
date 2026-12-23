import Foundation

struct ConversationMessage: Identifiable {
    let id = UUID()
    let role: Role
    /// What the UI and TTS show: no mood tags.
    let text: String
    /// What the LLM prompt re-reads (canonical `[mood:x:n]` tags kept) so tag compliance does not decay; nil = same as `text`.
    var rawText: String? = nil
    /// What the AI saw with this user turn (spec 4H): an on-request capture or the turn's camera frames.
    var images: [VisionImage] = []
    /// Assistant tool step (spec 4I): the calls it made. Kept in history like any turn.
    var toolCalls: [ToolCall] = []
    /// `tool` entry: one call's result. Kept in history like any turn.
    var toolResult: ToolResult? = nil
    let timestamp = Date()

    enum Role {
        case user
        case assistant
        /// A tool result (spec 4I).
        case tool
    }
}

extension Array where Element == ConversationMessage {
    /// Releases the pixels of every image except the newest image-bearing message's: older images are already
    /// collapsed to `(camera image)` in the prompt (`ImageHistory`), so only their ids and sizes are kept.
    mutating func releaseOlderImagePixels() {
        guard let newest = lastIndex(where: { !$0.images.isEmpty }) else { return }
        for i in 0..<newest where self[i].images.contains(where: { $0.hasPixels }) {
            self[i].images = self[i].images.map { $0.withoutPixels() }
        }
    }

    /// Appends a user message; when the previous entry is also a user message (its turn was interrupted before
    /// any reply), merges the two so the history keeps strictly alternating roles.
    mutating func appendUserMessage(_ text: String, images: [VisionImage] = []) {
        if let last = self.last, last.role == .user {
            removeLast()
            append(ConversationMessage(role: .user, text: last.text + " " + text, images: last.images + images))
        } else {
            append(ConversationMessage(role: .user, text: text, images: images))
        }
    }
}
