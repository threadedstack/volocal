import Combine
import Foundation

/// Coalesced text for the transcript overlay (decision 10). It subscribes to the pipeline only while the overlay
/// is on screen, and publishes at most 10 times a second, so streamed tokens neither re-render the chat per token
/// nor reach the face.
@MainActor
final class TranscriptModel: ObservableObject {
    /// Last few finished messages, oldest first.
    @Published private(set) var messages: [ConversationMessage] = []
    /// The reply being generated/spoken ("" when none).
    @Published private(set) var streaming = ""
    /// What the user is saying right now ("" unless listening).
    @Published private(set) var partial = ""

    static let keep = 6
    private var bag = Set<AnyCancellable>()

    func start(pipeline: VoicePipeline) {
        guard bag.isEmpty else { return }
        Publishers.CombineLatest4(pipeline.$conversationHistory, pipeline.$currentResponse,
                                  pipeline.$partialTranscript, pipeline.$state)
            .throttle(for: .milliseconds(100), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] history, response, partial, state in
                guard let self else { return }
                self.messages = Array(history.transcriptEntries.suffix(Self.keep))
                self.streaming = (state == .processing || state == .speaking) ? response : ""
                self.partial = state == .listening ? partial : ""
            }
            .store(in: &bag)
    }

    func stop() {
        bag.removeAll()
        messages = []; streaming = ""; partial = ""
    }
}
