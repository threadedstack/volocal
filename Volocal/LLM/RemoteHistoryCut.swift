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
    /// The memory block the last request carried (4.4): kept while the window's first exchange is the one it was built for, so the bytes before the
    /// window stay the same from request to request and the server's prefix cache holds.
    var memory: MemoryPart?
    /// A compaction step was asked for now (harness `compact_now`): the next request moves every covered exchange out.
    var stepNow = false

    /// What the server's template added to requests, as (messages carried, prompt tokens it reported less what the parts counted to): the latest report of
    /// each request size seen. They describe one server's template, not the conversation: a new conversation keeps them, another endpoint or model clears them.
    var samples: [FramingSample] = []
    private var endpoint: String?

    /// A new conversation: where the window began and the memory block are the conversation's; the calibration is not (cleared with it, the first request
    /// after a reset fell back on the loaded template's markers).
    func reset() { start = 0; anchor = nil; retainedID = nil; memory = nil; stepNow = false }

    /// The server the calibration was measured on: another base URL or model name makes it another template.
    func adopt(endpoint key: String) {
        guard key != endpoint else { return }
        endpoint = key; samples = []; lastCounted = nil
    }

    /// The request counted last meets the usage the server reported for it.
    func absorb(usage: Int?) {
        guard let usage, let p = lastCounted, p.messages > 0 else { return }
        lastCounted = nil
        samples.removeAll { $0.messages == p.messages }
        samples.append(FramingSample(messages: p.messages, extra: usage - p.tokens))
    }
}

struct FramingSample: Equatable { var messages: Int; var extra: Int }

extension RemoteHistoryCut {
    /// The framing per message and the fixed part of a request from the two reports furthest apart in size: the extra tokens grow by the framing for each
    /// message more, and what is left at no messages is fixed. Used only when it reproduces every report held without counting less than it proved (a
    /// small spread amplifies a token of tokenizer noise at 80 messages); nil otherwise, and with fewer than two sizes.
    static func framing(samples: [FramingSample]) -> (perMessage: Double, fixed: Int)? {
        guard let a = samples.min(by: { $0.messages < $1.messages }), let b = samples.max(by: { $0.messages < $1.messages }), a.messages != b.messages else { return nil }
        let per = max(0, Double(b.extra - a.extra) / Double(b.messages - a.messages))
        let fixed = max(0, Int((Double(b.extra) - per * Double(b.messages)).rounded(.up)))
        for s in samples where fixed + framing(per, messages: s.messages) < s.extra { return nil }
        return (per, fixed)
    }

    /// What the reports prove with no fit: the most extra tokens per message any of them showed, the fixed part spread over its messages. Never less
    /// than a report proved at its own size.
    static func proven(samples: [FramingSample]) -> Double? {
        samples.filter { $0.messages > 0 }.map { Double(max(0, $0.extra)) / Double($0.messages) }.max()
    }

    /// The framing of `messages` messages at `perMessage` tokens each, rounded up once over the whole (never per message: a fraction of a token
    /// reserved for each of 80 messages is more than an exchange).
    static func framing(_ perMessage: Double, messages: Int) -> Int {
        Int((perMessage * Double(max(0, messages)) - 1e-9).rounded(.up))
    }

    /// The tokens message `i` of `count` carries for its framing, so that the sum over the newest `m` messages is `framing(perMessage, m)`:
    /// the whole ceiling over any newest suffix, at most one token above the real cost.
    static func framing(_ perMessage: Double, messageFromNewest k: Int) -> Int {
        framing(perMessage, messages: k + 1) - framing(perMessage, messages: k)
    }
}

extension LLMManager {
    /// The fit of the remote request: the most turns the fitter keeps so that their text plus the framing of each message (`perMessage`, and the
    /// `framed` messages that are not turns, the system block) is inside `limit`. The fitter counts text only, so keeping `t` turns leaves
    /// `limit - perMessage * (t + framed)` for their text; `t` turns fit when the fitter keeps at most `t` of them in that budget. That holds from
    /// some `t` up (a larger `t` has a smaller budget and keeps fewer), so the smallest such `t` is found by halving, and it keeps the most.
    static func fitWhole(_ input: PromptFitter.Input, limit: Int, perMessage: Double, framed: Int, count: (String) -> Int) -> PromptFitter.Output {
        let widest = PromptFitter.fit(input, budget: max(8, limit), count: count)
        func keeping(_ t: Int) -> PromptFitter.Output { PromptFitter.fit(input, budget: max(8, limit - RemoteHistoryCut.framing(perMessage, messages: t + framed)), count: count) }
        var lo = 1, hi = max(1, widest.turns.count)   // at `hi` the budget is the smallest of the passes, so it keeps at most `hi`
        var best = keeping(hi)
        while lo < hi {
            let mid = (lo + hi) / 2
            let f = keeping(mid)
            if f.turns.count <= mid { hi = mid; best = f } else { lo = mid + 1 }
        }
        return best.turns.count <= hi ? best : keeping(hi)
    }

    /// The conversation of one remote request, cut to the remote window (context plan 4.1): the newest whole exchanges that fit the
    /// history room `H` of that window, by the same `HistoryWindow` the local prompt uses. The system block stays first. The start only
    /// moves when the room runs out, so the bytes of the request before the cut are the same from turn to turn.
    func cutForRemote(_ wired: [ChatMessage]) async -> [ChatMessage] { await remoteWindow(wired, commit: true).messages }

    /// The memory block the next request over `wired` will carry, worked out the way the request will (a step due now included) and left unchanged:
    /// what search must leave out for that request (4.9), since the request shows this block and not the last request's.
    func nextRemoteMemory(_ wired: [ChatMessage]) async -> MemoryPart? { await remoteWindow(wired, commit: false).memory }

    func remoteWindow(_ wired: [ChatMessage], commit: Bool) async -> (messages: [ChatMessage], memory: MemoryPart?) {
        var conversation = wired
        let system = conversation.first?.role == .system ? conversation.removeFirst() : nil
        guard !conversation.isEmpty else { return (wired, nil) }
        let window = await resolvedWindow()
        let budget = await local.budgetSnapshot(window: window.tokens).budget
        let ctx = local.context
        let costs = await ctx?.imageCosts(conversation.flatMap(\.images)) ?? [:]
        func imageTokens(_ m: ChatMessage) -> Int { m.images.reduce(0) { $0 + (costs[$1.id] ?? LlamaContext.imageFallbackTokens) } }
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
        // What the template adds per message and per request: the server's own reports of two requests of different sizes (its prompt tokens less what
        // the parts counted to), else of one (the loaded template's fixed `T` taken out), else the loaded template's role markers.
        remoteCut.adopt(endpoint: SettingsStore.shared.llm.remote.baseURL + "|" + SettingsStore.shared.llm.remote.modelName)
        remoteCut.absorb(usage: remoteIfBuilt?.lastStats.usage?.promptTokens)
        let perMessage: Double, fixed: Int
        if let fit = RemoteHistoryCut.framing(samples: remoteCut.samples) {
            (perMessage, fixed) = fit
        } else if let proven = RemoteHistoryCut.proven(samples: remoteCut.samples) {
            perMessage = proven; fixed = 0
        } else {
            perMessage = Double(await local.perMessageTemplateTokens() ?? 0); fixed = budget.template
        }
        // Every message carries the template's tokens: they are part of what it costs in the window.
        let sized = counts.enumerated().map { i, c in c + RemoteHistoryCut.framing(perMessage, messageFromNewest: counts.count - 1 - i) }
        // What the window leaves before the memory block: the window less the system block, the rules, the tools and the reply reserve (each
        // message carries its own template tokens in `sized`).
        let roomBase = max(0, window.tokens - budget.system - budget.rules - budget.tools - budget.reply - fixed)
        var hint = remoteCut.start > 0 && remoteCut.start < conversation.count
            && remoteCut.anchor == "\(conversation[remoteCut.start].role)|\(conversation[remoteCut.start].content)" ? remoteCut.start : 0
        // The step (4.4, remote): due when the cells left, `free`, are fewer than `e`, the mean exchange of the window; every exchange a note
        // covers then leaves at once, so the request's prefix changes once per step.
        let local = self.local
        let rules = Array(alwaysRules.prefix(remoteRuleCount()))
        let memCost = local.memoryCost(persona: local.persona, rules: rules, tools: local.promptTools.map(\.forLocal), count: local.tokenCounter)
        if local.memory?.enabled == true {
            let users = conversation.indices.filter { $0 >= hint && conversation[$0].role == .user }
            let held = sized[hint...].reduce(0, +)
            let free = roomBase - (remoteCut.memory?.tokens ?? 0) - held
            if remoteCut.stepNow || (!users.isEmpty && Double(free) < Double(held) / Double(users.count)) {
                hint = local.stepFormStart(conversation: conversation, from: hint)
            }
            if commit { remoteCut.stepNow = false }
        }
        let newest = conversation.lastIndex(where: { $0.role == .user }).map { sized[$0...].reduce(0, +) } ?? 0
        let settled = local.settleMemory(conversation: conversation, counts: sized, hint: hint, protectFrom: ImageHistory.newestImageIndex(conversation),
                                         roomBase: roomBase, newest: newest, snapshot: remoteCut.memory, cost: memCost)
        let start = settled.start
        if !commit { return ([], local.memory?.enabled == true ? settled.part : nil) }
        remoteCut.memory = local.memory?.enabled == true ? settled.part : nil
        remoteCut.start = start
        remoteCut.anchor = "\(conversation[start].role)|\(conversation[start].content)"
        remoteCut.retainedID = conversation[start].sourceID
        var kept = Array(conversation[start...])
        remoteCut.lastCounted = (budget.system + budget.tools + settled.part.tokens + counts[start...].reduce(0, +), kept.count + (system == nil ? 0 : 1))
        // The same fitter as the local prompt, over the remote window: the persona is cut and the newest message truncated exactly as
        // locally. The fitter's own framing is taken out (the server's template is what frames its messages); each message instead costs
        // what the template adds per message, found by measuring the whole request and fitting again by what it exceeds the window by.
        let tools = local.promptTools.map(\.forLocal)
        let suffix = PromptComposer.suffix(local.protectedSuffix, tools: tools)
        var persona = system?.content ?? "", protected = ""
        if !suffix.isEmpty, persona.hasSuffix(suffix) { persona = String(persona.dropLast(suffix.count)); protected = suffix }
        let hasToolSteps = kept.contains { $0.role == .tool || !$0.toolCalls.isEmpty }
        var input = local.template.fitInput(persona: persona, memory: settled.part.block.part, protectedSuffix: protected, history: kept, thinking: .off, imageTokens: { costs[$0.id] ?? LlamaContext.imageFallbackTokens },
                                            tooling: hasToolSteps ? ToolPrompt(format: local.toolFormat(), tools: tools) : nil)
        input.systemHead = ""; input.systemTail = ""; input.generationPrefix = ""
        for i in input.turns.indices { input.turns[i].head = ""; input.turns[i].tail = "" }
        let counter: (String) -> Int = { text in ctx?.tokenCountNow(text) ?? ContextBudget.estimate(text, charsPerToken: ratio) }
        let limit = window.tokens - budget.reply - budget.tools - fixed
        let fit = Self.fitWhole(input, limit: limit, perMessage: perMessage, framed: system == nil ? 0 : 1, count: counter)
        // A message the fitter left whole is sent as it is (its text is not re-written); one it cut carries the cut text.
        let source = kept
        kept = fit.turns.map { t in
            var m = LocalLlamaProvider.fittedMessage(source[t.source], body: t.body, keepImages: t.imageTokens != 0)
            if t.body == ChatTemplates.sanitize(source[t.source].content) { m.content = source[t.source].content }
            return m
        }
        let head = system.map { _ in [ChatMessage(role: .system, content: fit.persona + fit.memory + fit.suffix)] } ?? []
        if start > 0 || fit.droppedTurns > 0 || fit.newestTurnTruncated {
            logger.info("[llm.remote] window start=\(start) kept=\(kept.count) of=\(conversation.count) room=\(roomBase - settled.part.tokens) memory=\(settled.part.tokens) n=\(window.tokens) source=\(window.source.rawValue) fitted_dropped=\(fit.droppedTurns) newest_truncated=\(fit.newestTurnTruncated)")
        }
        return (head + kept, remoteCut.memory)
    }

    /// Characters per token over the messages that carry a count.
    private static func charsPerToken(_ messages: [ChatMessage]) -> Double? {
        var chars = 0, tokens = 0
        for m in messages { if let t = m.tokens, t > 0 { chars += m.content.count; tokens += t } }
        return tokens > 0 ? Double(chars) / Double(tokens) : nil
    }
}
