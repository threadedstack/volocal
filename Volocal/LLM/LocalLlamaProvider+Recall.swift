import Foundation

extension LocalLlamaProvider {
    /// The window the conversation lives in (context plan 4.1). On the remote path it is the server-reported size, else the user's
    /// value for the endpoint, else this loaded local model's `n` (the remote path always has the local fallback), else the planned
    /// size. Only the last two are known here; `RemoteWindow.resolve` (C03) takes the other two at integration.
    var recallWindow: Int { contextTokens }

    /// The cells the next turn's prompt leaves free after the newest message (context plan 4.10, `H₀ − h − u`), measured on the
    /// path that will answer. `conversation` is the whole live conversation ending in the newest user message (without a recall
    /// block). This is the one function `ContextBudget` (C03) replaces at integration. Local: the model's own template (role markers,
    /// tool block, mood prefill) and the history window. Remote: the system text and the `tools` array as the server receives them,
    /// no template of ours. Without a loaded tokenizer, counts are the UTF-8 byte count (never fewer than the real tokens).
    func recallFreeCells(conversation: [ChatMessage], remote: Bool) async -> Int {
        guard let newest = conversation.last else { return 0 }
        let ctx = context
        func count(_ text: String) -> Int { ctx?.tokenCountNow(text) ?? RecallBlock.estimatedTokens(text) }
        let costs = await ctx?.imageCosts(conversation.flatMap(\.images)) ?? [:]
        func tokens(_ m: ChatMessage) -> Int { count(m.content) + m.images.reduce(0) { $0 + (costs[$1.id] ?? 258) } }

        let offered = promptTools.map(\.forLocal)
        let system = count(persona + PromptComposer.suffix(protectedSuffix, tools: offered))
        let reserve = sampling.maxTokens + (thinking == .on ? sampling.thinkBudget : 0)
        let template: Int
        let history: Int
        if remote {
            template = offered.isEmpty ? 0 : count(ToolFormats.toolsJSON(offered).joined(separator: "\n"))
            history = conversation.dropLast().reduce(0) { $0 + tokens($1) }
        } else {
            let tooling: ToolPrompt? = offered.isEmpty ? nil : ToolPrompt(format: toolFormat(), tools: offered)
            // Role markers, tool block and mood prefill: the prompt with every message emptied.
            var blank = [ChatMessage(role: .system, content: "")]
            blank += conversation.map { var m = $0; m.content = ""; m.images = []; return m }
            template = count(self.template.render(blank, addGenerationPrompt: true, thinking: thinking, tooling: tooling))
                + (thinking == .off ? count(Self.moodPrefillStub) : 0)
            // The history the window keeps in front of the newest message.
            let start = HistoryWindow.start(roles: conversation.map(\.role), tokens: conversation.map(tokens), config: historyWindow, startHint: 0,
                                            protectFrom: ImageHistory.newestImageIndex(conversation))
            history = conversation[start...].dropLast().reduce(0) { $0 + tokens($1) }
        }
        return RecallRoom.freeCells(contextTokens: recallWindow, system: system, template: template, reserve: reserve, history: history, newest: tokens(newest))
    }
}
