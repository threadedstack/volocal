import SwiftUI

/// The former chat screen, now an optional transcript laid over the face (`face.transcript`, off by default).
/// It never takes touches (the face's tap still toggles the drawer) and never animates, so streamed text does
/// not flicker: the streaming bubble has one fixed identity and its text arrives coalesced (`TranscriptModel`).
struct TranscriptOverlay: View {
    @EnvironmentObject var pipeline: VoicePipeline
    @StateObject private var model = TranscriptModel()

    var body: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            ForEach(model.messages) { MessageBubble(message: $0) }
            if !model.streaming.isEmpty {
                MessageBubble(message: .streaming(model.streaming)).id("streaming")
            }
            if !model.partial.isEmpty {
                Text(model.partial).font(.caption).foregroundStyle(.blue)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: 260, alignment: .bottom)   // below the mouth, never over the eyes
        .clipped()
        .mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.2)))
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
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

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 60) }

            Text(message.text)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(message.role == .user ? Color.blue.opacity(0.85) : Color(.systemGray5).opacity(0.85))
                .foregroundStyle(message.role == .user ? .white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            if message.role == .assistant { Spacer(minLength: 60) }
        }
    }
}
