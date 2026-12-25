import Foundation

private let logger = VLog.logger("llm")

/// What the remote cut keeps between requests: where the window began (so the start only moves when the cells run out and the request
/// bytes before it stay the same from turn to turn), and what the last request measured.
@MainActor
final class RemoteHistoryCut {
    /// Index into the conversation of the last request where the window began, and the message there.
    var start = 0
    var anchor: String?
    /// The message the last request's window began at, for the in-RAM history; nil until a request, cleared by the manager before each pass.
    var retainedID: UUID?
    /// The last request: tokens its parts counted to (system block, tools, messages) and the messages it carried, to read the
    /// server's reported prompt tokens against.
    var lastCounted: (tokens: Int, messages: Int)?

    func reset() { start = 0; anchor = nil; retainedID = nil; lastCounted = nil }
}

extension LLMManager {
    /// The conversation of one remote request, cut to the remote window (context plan 4.1): the newest whole exchanges that fit the
    /// history room `H` of that window, by the same `HistoryWindow` the local prompt uses. The system block stays first. The start only
    /// moves when the room runs out, so the bytes of the request before the cut are the same from turn to turn.
    func cutForRemote(_ wired: [ChatMessage]) async -> [ChatMessage] {
        var conversation = wired
        let system = conversation.first?.role == .system ? conversation.removeFirst() : nil
        guard !conversation.isEmpty else { return wired }
        let window = await resolvedWindow()
        let budget = await local.budgetSnapshot(window: window.tokens).budget
        let ctx = local.context
        let costs = await ctx?.imageCosts(conversation.flatMap(\.images)) ?? [:]
        func imageTokens(_ m: ChatMessage) -> Int { m.images.reduce(0) { $0 + (costs[$1.id] ?? 258) } }
        let ratio = Self.charsPerToken(conversation)
        let tokenizer = local.tokenizerID ?? "remote:" + SettingsStore.shared.llm.remote.modelName
        // A tool step's calls are part of its message on the wire.
        func wireText(_ m: ChatMessage) -> String {
            m.toolCalls.isEmpty ? m.content : m.content + m.toolCalls.map { $0.name + OpenAIToolFormat.argumentsJSON($0) }.joined()
        }
        var counts = await ContextBudget.messageTokens(conversation, tokenizer: tokenizer, imageTokens: imageTokens, count: { text in
            if let ctx { return await ctx.tokenCount(text) }
            return ContextBudget.estimate(text, charsPerToken: ratio)
        })
        for (i, m) in conversation.enumerated() where !m.toolCalls.isEmpty {
            let extra = wireText(m).count - m.content.count
            if extra > 0 { counts[i] += ctx != nil ? await ctx!.tokenCount(String(wireText(m).suffix(extra))) : ContextBudget.estimate(String(wireText(m).suffix(extra)), charsPerToken: ratio) }
        }
        // What the template adds per message: the server's own report when it sent one (its prompt tokens less what the parts counted
        // to), else the loaded template's role markers.
        let perMessage: Int
        if let usage = remoteIfBuilt?.lastStats.usage?.promptTokens, let last = remoteCut.lastCounted, last.messages > 0 {
            perMessage = Int((Double(max(0, usage - last.tokens)) / Double(last.messages)).rounded(.up))
        } else {
            perMessage = await local.perMessageTemplateTokens() ?? 0
        }
        let room = max(0, budget.historyRoom + budget.template - perMessage * conversation.count)
        let hint = remoteCut.start > 0 && remoteCut.start < conversation.count
            && remoteCut.anchor == "\(conversation[remoteCut.start].role)|\(conversation[remoteCut.start].content)" ? remoteCut.start : 0
        let start = HistoryWindow.start(roles: conversation.map(\.role), tokens: counts, room: room, startHint: hint,
                                        protectFrom: ImageHistory.newestImageIndex(conversation))
        remoteCut.start = start
        remoteCut.anchor = "\(conversation[start].role)|\(conversation[start].content)"
        remoteCut.retainedID = conversation[start].sourceID
        let kept = Array(conversation[start...])
        remoteCut.lastCounted = (budget.system + budget.tools + counts[start...].reduce(0, +), kept.count)
        if start > 0 { logger.info("[llm.remote] window start=\(start) kept=\(kept.count) of=\(conversation.count) room=\(room) n=\(window.tokens) source=\(window.source.rawValue)") }
        return (system.map { [$0] } ?? []) + kept
    }

    /// Characters per token over the messages that carry a count.
    private static func charsPerToken(_ messages: [ChatMessage]) -> Double? {
        var chars = 0, tokens = 0
        for m in messages { if let t = m.tokens, t > 0 { chars += m.content.count; tokens += t } }
        return tokens > 0 ? Double(chars) / Double(tokens) : nil
    }
}
