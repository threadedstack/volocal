import Foundation

extension LocalLlamaProvider {
    /// What `run` builds from a conversation before generating: the history window, the fitted turns, the rendered prompt.
    struct Assembled {
        var windowStart: Int
        var chat: [ChatMessage]
        var fit: PromptFitter.Output
        var rendered: [ChatMessage]
        var prompt: String
        /// The prompt with the mood prefill opened (`moodStub`), nil when no stub was asked for or the template cannot place it.
        var stubbed: String?
    }

    /// The window, fitter and template steps of a turn, moved out of `run` unchanged so a test can drive them with an injected
    /// tokenizer. `counts` are the tokens of each message of `conversation` (images included), `fitReserve` what the fitter keeps
    /// free (reply, thinking allowance, continuation prefix, tool allowance), `fit` the fitter bound to the loaded context.
    static func assemble(conversation: [ChatMessage], counts: [Int], hint: Int, historyWindow: HistoryWindow.Config, persona: String,
                         protectedSuffix: String, renderTools: [ToolSpec], tooling: ToolPrompt?, template: ChatTemplate, thinking: ThinkingMode,
                         fitReserve: Int, imageTokens: (VisionImage) -> Int, moodStub: String?,
                         fit fitter: (PromptFitter.Input, Int) async -> PromptFitter.Output) async -> Assembled {
        let windowStart = HistoryWindow.start(roles: conversation.map(\.role), tokens: counts, config: historyWindow, startHint: hint,
                                              protectFrom: ImageHistory.newestImageIndex(conversation))
        let chat = Array(conversation[windowStart...])
        let fit = await fitter(
            template.fitInput(persona: persona, protectedSuffix: PromptComposer.suffix(protectedSuffix, tools: renderTools), history: chat, thinking: thinking,
                               imageTokens: imageTokens, tooling: tooling),
            fitReserve)
        var rendered: [ChatMessage] = [ChatMessage(role: .system, content: fit.persona + fit.suffix)]
        for t in fit.turns {
            // The turn keeps its role, tool calls and call id; images stay unless the fitter collapsed them to text.
            rendered.append(fittedMessage(chat.indices.contains(t.source) ? chat[t.source] : ChatMessage(role: .user, content: ""),
                                          body: t.body, keepImages: t.imageTokens != 0))
        }
        let prompt = template.render(rendered, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
        var stubbed: String?
        if let stub = moodStub {
            let withStub = template.render(rendered + [ChatMessage(role: .assistant, content: stub)],
                                           addGenerationPrompt: true, thinking: thinking, continueFinalAssistant: true, tooling: tooling)
            if withStub.hasSuffix(stub) { stubbed = withStub }
        }
        return Assembled(windowStart: windowStart, chat: chat, fit: fit, rendered: rendered, prompt: prompt, stubbed: stubbed)
    }
}
