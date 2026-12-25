import Foundation

extension LocalLlamaProvider {
    /// What `run` builds from a conversation before generating: the history window, the fitted turns, the rendered prompt.
    struct Assembled {
        var windowStart: Int
        var chat: [ChatMessage]
        var fit: PromptFitter.Output
        var rendered: [ChatMessage]
        var prompt: String
    }

    /// The window, fitter and template steps of a turn, moved out of `run` unchanged so a test can drive them with an injected
    /// tokenizer. `counts` are the tokens of each message of `conversation` (images included), `fitReserve` what the fitter keeps
    /// free (reply, thinking allowance, continuation prefix, tool allowance), `fit` the fitter bound to the loaded context.
    /// `onWindow` runs right after the window is chosen, before anything is awaited, as `run` wrote its window state; `reserve`
    /// is awaited after it, as the prefix and tool tokens were.
    static func assemble(conversation: [ChatMessage], counts: [Int], hint: Int, historyWindow: HistoryWindow.Config, persona: String,
                         rules: [String] = [], protectedSuffix: String, renderTools: [ToolSpec], tooling: ToolPrompt?, template: ChatTemplate, thinking: ThinkingMode,
                         onWindow: (_ windowStart: Int, _ kept: Int) -> Void, reserve: () async -> Int, imageTokens: (VisionImage) -> Int,
                         fit fitter: (PromptFitter.Input, Int) async -> PromptFitter.Output) async -> Assembled {
        let windowStart = HistoryWindow.start(roles: conversation.map(\.role), tokens: counts, config: historyWindow, startHint: hint,
                                              protectFrom: ImageHistory.newestImageIndex(conversation))
        let chat = Array(conversation[windowStart...])
        onWindow(windowStart, chat.count)
        let fitReserve = await reserve()
        let fit = await fitter(
            template.fitInput(persona: persona, rules: rules, protectedSuffix: PromptComposer.suffix(protectedSuffix, tools: renderTools), history: chat, thinking: thinking,
                               imageTokens: imageTokens, tooling: tooling),
            fitReserve)
        var rendered: [ChatMessage] = [ChatMessage(role: .system, content: fit.persona + fit.rules + fit.suffix)]
        for t in fit.turns {
            // The turn keeps its role, tool calls and call id; images stay unless the fitter collapsed them to text.
            rendered.append(fittedMessage(chat.indices.contains(t.source) ? chat[t.source] : ChatMessage(role: .user, content: ""),
                                          body: t.body, keepImages: t.imageTokens != 0))
        }
        let prompt = template.render(rendered, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
        return Assembled(windowStart: windowStart, chat: chat, fit: fit, rendered: rendered, prompt: prompt)
    }

    /// The prompt with the mood prefill opened (M03), nil when the template cannot place it.
    static func stubbedPrompt(rendered: [ChatMessage], stub: String, template: ChatTemplate, thinking: ThinkingMode, tooling: ToolPrompt?) -> String? {
        let withStub = template.render(rendered + [ChatMessage(role: .assistant, content: stub)],
                                       addGenerationPrompt: true, thinking: thinking, continueFinalAssistant: true, tooling: tooling)
        return withStub.hasSuffix(stub) ? withStub : nil
    }
}
