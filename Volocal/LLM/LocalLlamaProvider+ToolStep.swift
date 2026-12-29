import Foundation

/// The cells one tool step takes in the next pass besides the text of its results. A pass that ends in a call is read into the cells; the
/// pass after the result carries the call and the result as two more messages. For that pass to read only them, the window has to start where
/// the first pass's did, so everything the step adds must fit the cells the first pass left free: the result is bounded by the free cells
/// less what the step takes around it (context plan 4.10, 4.11).
extension LocalLlamaProvider {
    /// The tokens a step adds to the prompt with empty results: the prompt with the assistant entry (its calls, in the markup the model wrote them
    /// when it is known) and one result entry per call, less the same prompt without them. `stub` is the text the pass after the results opens the
    /// reply with, when it opens one. Measured on the template the prompt is rendered with, so framing, wrappers and role markers are in it.
    static func toolStepCells(template: ChatTemplate, thinking: ThinkingMode, tooling: ToolPrompt?, calls: [ToolCall], callText: String?, prose: String = "", stub: String?,
                              count: (String) -> Int) -> Int {
        let base = [ChatMessage(role: .system, content: "x"), ChatMessage(role: .user, content: "x")]
        let step = [ChatMessage(role: .assistant, content: prose, toolCalls: calls, toolCallText: callText)]
            + calls.map { ChatMessage(role: .tool, content: "", toolCallID: $0.id) }
        let before = template.render(base, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
        let rendered = base + step
        let after = stub.flatMap { Self.stubbedPrompt(rendered: rendered, stub: $0, template: template, thinking: thinking, tooling: tooling) }
            ?? template.render(rendered, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
        return max(0, count(after) - count(before))
    }

    /// `toolStepCells` for the loaded model and the tools on offer now; the estimate of the call's text when no model is loaded.
    func toolStepCells(calls: [ToolCall], callText: String?, prose: String = "") -> Int {
        let tools = promptTools.map(\.forLocal)
        guard llamaContext != nil else {
            return ContextBudget.estimate(callText ?? calls.map { $0.name + ($0.body ?? "") }.joined(separator: " "), charsPerToken: nil)
        }
        let tooling = ToolPrompt(format: toolFormat(), tools: tools)
        let stub = moodPrefillActive && thinking == .off ? Self.moodPrefillStub : nil
        return Self.toolStepCells(template: template, thinking: thinking, tooling: tooling, calls: calls, callText: callText, prose: prose, stub: stub, count: tokenCounter)
    }
}

extension LLMManager {
    /// The cells the step of `calls` takes around its results in the pass that follows (see `LocalLlamaProvider.toolStepCells`).
    func toolStepCells(calls: [ToolCall], callText: String?, prose: String = "") -> Int { local.toolStepCells(calls: calls, callText: callText, prose: prose) }
}
