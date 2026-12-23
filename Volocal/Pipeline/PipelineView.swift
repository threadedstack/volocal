import SwiftUI

/// The former chat screen, now an optional transcript laid over the face (`face.transcript`, off by default).
/// It never takes touches (the face's tap still toggles the drawer) and never animates, so streamed text does
/// not flicker: the streaming bubble has one fixed identity and its text arrives coalesced (`TranscriptModel`).
struct TranscriptOverlay: View {
    @EnvironmentObject var pipeline: VoicePipeline
    @StateObject private var model = TranscriptModel()
    /// F08: nil in portrait (under the mouth); in landscape the room beside the face (a column on the leading
    /// side, with tighter bubbles).
    var sides: FaceSides?

    var body: some View {
        let landscape = sides != nil
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            ForEach(model.messages) { MessageBubble(message: $0, compact: landscape) }
            if !model.streaming.isEmpty {
                MessageBubble(message: .streaming(model.streaming), compact: landscape).id("streaming")
            }
            if !model.partial.isEmpty {
                Text(model.partial).font(.caption).foregroundStyle(.blue)
            }
        }
        .padding(.horizontal, landscape ? 8 : 16)
        // Portrait: below the mouth, never over the eyes. Landscape: beside the face, the height of the screen.
        .frame(maxWidth: sides.map { min(240, $0.leading) } ?? .infinity, maxHeight: landscape ? .infinity : 260, alignment: .bottom)
        .clipped()
        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.2)))
        .harnessFrame("transcript")
        .padding(.leading, landscape ? 8 : 0)
        .padding(.bottom, landscape ? 8 : 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: landscape ? .bottomLeading : .bottom)
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
        .accessibilityIdentifier("face.transcript")
        .onAppear { model.start(pipeline: pipeline) }
        .onDisappear { model.stop() }
    }
}

extension ConversationMessage {
    /// A placeholder for the reply in progress; its `id` changes per instance, so the overlay pins the view id.
    static func streaming(_ text: String) -> ConversationMessage { ConversationMessage(role: .assistant, text: text) }
}

// MARK: - Message Bubble

struct MessageBubble: View {
    let message: ConversationMessage
    /// The narrow landscape column: less padding and a smaller gap on the other speaker's side.
    var compact = false

    var body: some View {
        if message.role == .tool {
            Text(message.text)   // tool steps: one compact line, no bubble
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, compact ? 6 : 14)
        } else {
        HStack {
            if message.role == .user { Spacer(minLength: compact ? 16 : 60) }

            Text(message.text)
                .padding(.horizontal, compact ? 10 : 14)
                .padding(.vertical, 10)
                .background(message.role == .user ? Color.blue.opacity(0.85) : Color(.systemGray5).opacity(0.85))
                .foregroundStyle(message.role == .user ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            if message.role == .assistant { Spacer(minLength: compact ? 16 : 60) }
        }
        }
    }
}
