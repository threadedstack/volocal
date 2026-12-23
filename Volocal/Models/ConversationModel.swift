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
    /// How many of the LAST `images` are continuous camera frames (V05): they get the frame hint and are replaced, not
    /// added to, when an interrupted turn is merged.
    var frameCount = 0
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
    /// `frameCount`: the trailing `images` that are continuous frames. On a merge the new frames (selected over the merged
    /// span) replace the earlier message's frames; attached images are kept.
    mutating func appendUserMessage(_ text: String, images: [VisionImage] = [], frameCount: Int = 0) {
        if let last = self.last, last.role == .user {
            removeLast()
            let frames = frameCount > 0 ? [VisionImage](images.suffix(frameCount)) : [VisionImage](last.images.suffix(last.frameCount))
            let attached = [VisionImage](last.images.dropLast(last.frameCount)) + [VisionImage](images.dropLast(frameCount))
            var m = ConversationMessage(role: .user, text: last.text + " " + text, images: attached + frames)
            m.frameCount = frames.count
            append(m)
        } else {
            var m = ConversationMessage(role: .user, text: text, images: images)
            m.frameCount = Swift.min(frameCount, images.count)
            append(m)
        }
    }
}
