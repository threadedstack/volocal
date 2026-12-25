import Foundation

extension LocalLlamaProvider {
    /// What `run` builds from a conversation before generating: the history window, the fitted turns, the rendered prompt.
    struct Assembled {
        var windowStart: Int
        var chat: [ChatMessage]
        var fit: PromptFitter.Output
        var rendered: [ChatMessage]
        var prompt: String
        /// The tokens of the prompt as the turn will read it (images at their measured cost), counted whole.
        var tokens = 0
    }

    /// The window, fitter and template steps of a turn, moved out of `run` so a test can drive them with an injected tokenizer.
    /// `counts` are the tokens of each message of `conversation` (images included), `room` the history room `H` of the budget
    /// (`ContextBudget.historyRoom`), `fitReserve` what the fitter keeps free (reply, thinking allowance, continuation prefix and the
    /// measured tool block), `fit` the fitter bound to the loaded context. `onWindow` runs right after the window is chosen.
    /// The fitter counts the parts of the prompt; the rendered prompt is then counted whole by `promptTokens` and must fit
    /// `limit` (the context less the reply reserve). Whatever it exceeds by (boundary merges, the template's own tokens) is taken
    /// from the fitter's reserve and the prompt is fitted again, so the prompt always stays inside the context with no margin typed in.
    /// `finalPrompt` renders what the turn will really send (the continuation or the mood prefill included); nil: the plain render.
    static func assemble(conversation: [ChatMessage], counts: [Int], hint: Int, room: Int, persona: String,
                         rules: [String] = [], memory: String = "", protectedSuffix: String, renderTools: [ToolSpec], tooling: ToolPrompt?, template: ChatTemplate, thinking: ThinkingMode,
                         onWindow: (_ windowStart: Int, _ kept: Int) -> Void, reserve: () async -> Int, imageTokens: (VisionImage) -> Int,
                         fit fitter: (PromptFitter.Input, Int) async -> PromptFitter.Output,
                         limit: Int, promptTokens: (String) async -> Int,
                         finalPrompt: (([ChatMessage]) -> String?)? = nil) async -> Assembled {
        let windowStart = HistoryWindow.start(roles: conversation.map(\.role), tokens: counts, room: room, startHint: hint,
                                              protectFrom: ImageHistory.newestImageIndex(conversation))
        let chat = Array(conversation[windowStart...])
        onWindow(windowStart, chat.count)
        let fitReserve = await reserve()
        var over = 0
        var previous: Int?
        while true {
            let fit = await fitter(
                template.fitInput(persona: persona, rules: rules, memory: memory, protectedSuffix: PromptComposer.suffix(protectedSuffix, tools: renderTools), history: chat, thinking: thinking,
                                   imageTokens: imageTokens, tooling: tooling),
                fitReserve + over)
            var rendered: [ChatMessage] = [ChatMessage(role: .system, content: fit.persona + fit.rules + fit.memory + fit.suffix)]
            for t in fit.turns {
                // The turn keeps its role, tool calls and call id; images stay unless the fitter collapsed them to text.
                rendered.append(fittedMessage(chat.indices.contains(t.source) ? chat[t.source] : ChatMessage(role: .user, content: ""),
                                              body: t.body, keepImages: t.imageTokens != 0))
            }
            let prompt = template.render(rendered, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
            // Counted whole, plus the images at their measured cost (an image is not in the prompt string).
            let tokens = await promptTokens(finalPrompt?(rendered) ?? prompt) + fit.turns.reduce(0) { $0 + $1.imageTokens }
            let excess = tokens - limit
            // Inside the limit, or a pass that no longer shrinks the prompt (only the newest turn is left): done.
            if excess <= 0 || fit.turns.count <= 1 || previous.map({ tokens >= $0 }) == true {
                return Assembled(windowStart: windowStart, chat: chat, fit: fit, rendered: rendered, prompt: prompt, tokens: tokens)
            }
            previous = tokens
            over += excess
        }
    }

    /// The prompt with the mood prefill opened (M03), nil when the template cannot place it.
    static func stubbedPrompt(rendered: [ChatMessage], stub: String, template: ChatTemplate, thinking: ThinkingMode, tooling: ToolPrompt?) -> String? {
        let withStub = template.render(rendered + [ChatMessage(role: .assistant, content: stub)],
                                       addGenerationPrompt: true, thinking: thinking, continueFinalAssistant: true, tooling: tooling)
        return withStub.hasSuffix(stub) ? withStub : nil
    }
}
