import Foundation

extension LocalLlamaProvider {
    /// The cells the next turn's prompt leaves free after the newest message (context plan 4.10): measured on the loaded
    /// model and its template. `conversation` is the whole live conversation ending in the newest user message (without a
    /// recall block). Works with no model loaded (token counts are then estimated), which is the remote path's case.
    func recallFreeCells(conversation: [ChatMessage]) async -> Int {
        guard let newest = conversation.last else { return 0 }
        let ctx = context
        func count(_ text: String) -> Int { ctx?.tokenCountNow(text) ?? RecallBlock.estimatedTokens(text) }
        let costs = await ctx?.imageCosts(conversation.flatMap(\.images)) ?? [:]
        func tokens(_ m: ChatMessage) -> Int { count(m.content) + m.images.reduce(0) { $0 + (costs[$1.id] ?? 258) } }

        let offered = promptTools.map(\.forLocal)
        let tooling: ToolPrompt? = offered.isEmpty ? nil : ToolPrompt(format: toolFormat(), tools: offered)
        // Role markers, tool block and mood prefill: the prompt with every message emptied.
        var blank = [ChatMessage(role: .system, content: "")]
        blank += conversation.map { var m = $0; m.content = ""; m.images = []; return m }
        let template = count(self.template.render(blank, addGenerationPrompt: true, thinking: thinking, tooling: tooling))
            + (thinking == .off ? count(Self.moodPrefillStub) : 0)
        let system = count(persona + PromptComposer.suffix(protectedSuffix, tools: offered))
        let reserve = sampling.maxTokens + (thinking == .on ? sampling.thinkBudget : 0)
        // The history the window keeps in front of the newest message.
        let start = HistoryWindow.start(roles: conversation.map(\.role), tokens: conversation.map(tokens), config: historyWindow, startHint: 0,
                                        protectFrom: ImageHistory.newestImageIndex(conversation))
        let history = conversation[start...].dropLast().reduce(0) { $0 + tokens($1) }
        return RecallRoom.freeCells(contextTokens: contextTokens, system: system, template: template, reserve: reserve, history: history, newest: tokens(newest))
    }
}
