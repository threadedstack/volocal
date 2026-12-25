import Foundation

/// Why a backend asks the pipeline to discard what it already consumed (spec 4A, decision 8).
enum ResetReason: Equatable, Sendable {
    /// Start the turn over: clear the ThinkFilter, MoodTagParser, SentenceBuffer, pending mood, ALL unplayed
    /// segments, `currentResponse` and the turn's raw/clean history strings.
    case restart
    /// Same turn, new source (e.g. remote -> local after a mid-stream failure): clear ONLY the ThinkFilter and
    /// MoodTagParser (re-armed with `expectTag: false`); queued text, the sentence buffer and the pending mood stay.
    case `continue`
}

/// One item of a backend's reply stream (spec 4A).
enum LLMEvent: Equatable, Sendable {
    case token(String)
    /// The model asked for tools (spec 4I): one step's calls, in order. The reply pauses until results are in history.
    case toolCalls([ToolCall])
    /// The remote started streaming a tool call (first `tool_calls` delta). A signal only, like `.reasoning`: the router
    /// counts it as the first content (budget, stall watchdog); the pipeline ignores it.
    case toolCallStarted
    case reset(ResetReason)
    case routeChanged(to: String)
    /// The model is reasoning (remote `reasoning_content`). A SIGNAL ONLY: never spoken, never parsed, never
    /// put in history.
    case reasoning
}

/// A source of assistant replies: the on-device llama.cpp model (`LocalLlamaProvider`), a remote
/// OpenAI-compatible server (R01) or the router that picks between them (R02). The pipeline consumes only this.
///
/// `messages` is the conversation, oldest first, alternating user/assistant and ending with the user message to
/// answer. A leading `.system` message, when present, replaces the backend's own persona text for that call.
@MainActor
protocol LLMBackend: AnyObject {
    /// A stable id shown in the UI and `state.llm.backend` (`"local"`, `"remote"`, `"router"`).
    var backendID: String { get }
    var isReady: Bool { get }
    /// Starts a reply. A newer call supersedes the previous stream (which finishes without another token).
    /// The stream finishes normally on completion or cancellation, and throws on a failure.
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error>
    /// Aborts the reply in flight, if any.
    func cancel()
    /// The call markup of the step just emitted as `.toolCalls`, exactly as generated (local models); nil for a remote
    /// step. Read by the pipeline right after the step; stored on the history entry as `toolCallText`.
    var lastToolCallText: String? { get }
}

extension LLMBackend {
    var lastToolCallText: String? { nil }
    /// A turn with no tools offered.
    func streamResponse(messages: [ChatMessage], params: SamplingParams) -> AsyncThrowingStream<LLMEvent, Error> {
        streamResponse(messages: messages, params: params, tools: [])
    }
}

/// Maps the UI/pipeline conversation to the backend's message type. A user message's recalled lines go in front of
/// its text, for every backend.
extension Array where Element == ConversationMessage {
    var chatMessages: [ChatMessage] {
        map { m in
            switch m.role {
            case .user: return ChatMessage(role: .user, content: RecallBlock.prompt(recall: m.recall, rules: m.rules, text: m.rawText ?? m.text), images: m.images, frameCount: m.frameCount,
                                            tokens: m.carriesInjection ? nil : m.tokens, tokenizer: m.carriesInjection ? nil : m.tokenizer, sourceID: m.id)
            case .assistant: return ChatMessage(role: .assistant, content: m.rawText ?? m.text, images: m.images, toolCalls: m.toolCalls, toolCallText: m.toolCallText,
                                                tokens: m.tokens, tokenizer: m.tokenizer, sourceID: m.id)
            case .tool: return ChatMessage(role: .tool, content: m.toolResult?.text ?? m.text, images: m.toolResult?.images ?? m.images,
                                           toolCallID: m.toolResult?.callID, tokens: m.tokens, tokenizer: m.tokenizer, sourceID: m.id)
            }
        }
    }
}

/// Bounded history for the voice loop (R3-7): the last `maxTurns` turns or `maxTokens` tokens, whichever is
/// smaller, oldest dropped first in WHOLE turns. A cut drops `slackTurns` extra turns so the new start stays
/// put for the next turns: a window that slid by one turn per reply would change the token prefix every turn and
/// defeat the rolling checkpoint.
enum HistoryWindow {
    struct Config: Equatable, Sendable {
        var maxTurns = 6
        var maxTokens = 600
        var slackTurns = 2
    }

    /// First kept message index (always a user message, never past the newest user message). `startHint` is the
    /// previous call's result: reused while it still fits so the prefix stays stable. `tokens` include image
    /// tokens. `protectFrom` is the index of the newest message carrying images (V02): the window never starts
    /// after the user turn that holds it, like the newest user turn itself.
    static func start(roles: [ChatMessage.Role], tokens: [Int], config: Config, startHint: Int = 0, protectFrom: Int? = nil) -> Int {
        precondition(roles.count == tokens.count)
        let n = roles.count
        guard n > 0, let lastUser = roles.lastIndex(of: .user) else { return 0 }
        let userIdx = roles.indices.filter { roles[$0] == .user }
        func fits(_ s: Int) -> Bool {
            let turns = userIdx.filter { $0 >= s }.count
            return turns <= max(1, config.maxTurns) && tokens[s...].reduce(0, +) <= config.maxTokens
        }
        let floor = protectFrom.flatMap { p in userIdx.last(where: { $0 <= p }) }   // the user turn holding the newest image
        func capped(_ s: Int) -> Int { floor.map { min(s, $0) } ?? s }
        var s = userIdx.first(where: { $0 >= min(max(startHint, 0), lastUser) }) ?? lastUser
        if fits(s) || s == lastUser { return capped(s) }
        // Over the cap: drop whole turns until it fits, then `slackTurns` more (keeping the newest turn).
        var k = userIdx.firstIndex(of: s) ?? 0
        while k < userIdx.count - 1, !fits(userIdx[k]) { k += 1 }
        k = min(k + max(0, config.slackTurns), userIdx.count - 1)
        s = userIdx[k]
        return capped(s)
    }
}
