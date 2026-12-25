import Foundation

extension LLMManager {
    /// The budget of the next turn with the live conversation in it (context plan 4.1, 4.10): the window of the path that will answer (the remote
    /// window of 4.1 on a remote mode), the system block, tools, reply reserve and template as `ContextBudget` measures them, and the history the
    /// window keeps with the newest message counted as `incoming`. `free` is `H₀ − h − u` with `rec` = 0, the room a recall block may take.
    /// `conversation` is the whole live conversation ending in the newest user message, without a recall block.
    /// `reportedWindow`: what the endpoint reports for its window; the default asks the server (and caches the answer), a test passes its own.
    func recallBudget(conversation: [ChatMessage], settings: SettingsStore = .shared,
                      reportedWindow: ((RemoteServerConfig) async -> Int?)? = nil) async -> ContextBudget {
        let window: ResolvedWindow
        if let reportedWindow, settings.llm.mode != .localOnly {
            let loaded = local.context != nil, n = local.contextTokens
            window = RemoteWindow.resolve(reported: await reportedWindow(settings.llm.remote), user: settings.llm.remote.contextWindow, local: loaded ? n : nil, planned: n)
        } else {
            window = await resolvedWindow(settings: settings)
        }
        var budget = forPath(await local.budgetSnapshot(window: window.tokens).budget, settings: settings)
        guard let newest = conversation.last else { return budget }
        let (counts, start) = await windowStart(conversation: conversation, room: budget.historyRoom)
        budget.history = counts[start...].reduce(0, +)
        budget.incoming = counts.last ?? 0
        budget.recall = 0
        _ = newest
        return budget
    }

    /// The message counts of `conversation` and the index of the first message the prompt window keeps (`HistoryWindow.start`): what is
    /// before it is not in the prompt (the free cells, and the topic rules a dropped message carried).
    func windowStart(conversation: [ChatMessage], room: Int? = nil) async -> (counts: [Int], start: Int) {
        var roomValue = room
        if roomValue == nil { roomValue = await budgetReport().budget.historyRoom }
        let room = roomValue ?? 0
        let ctx = local.context
        let costs = await ctx?.imageCosts(conversation.flatMap(\.images)) ?? [:]
        func imageTokens(_ m: ChatMessage) -> Int { m.images.reduce(0) { $0 + (costs[$1.id] ?? LlamaContext.imageFallbackTokens) } }
        let counts = await ContextBudget.messageTokens(conversation, tokenizer: local.tokenizerID, imageTokens: imageTokens, count: { text in
            if let ctx { return await ctx.tokenCount(text) }
            return ContextBudget.estimate(text, charsPerToken: nil)
        })
        let start = HistoryWindow.start(roles: conversation.map(\.role), tokens: counts, room: room, startHint: 0,
                                        protectFrom: ImageHistory.newestImageIndex(conversation))
        return (counts, start)
    }
}
