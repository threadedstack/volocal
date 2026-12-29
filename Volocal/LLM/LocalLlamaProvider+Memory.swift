import Foundation

/// The memory block of a local prompt (context plan 4.2, 4.4): which part of the saved history the prompt carries besides the live window,
/// settled together with where the window starts.
extension LocalLlamaProvider {
    /// What the tokens of a block text are in the system block: the block's part after the rules and before the instruction, measured with
    /// the system text around it, less the system text without it.
    func memoryCost(persona: String, rules: [String], tools: [ToolSpec], count: @escaping (String) -> Int) -> (String) -> Int {
        let side = rules.isEmpty ? persona : persona + PromptComposer.separator + RulesBlock.render(rules)
        let suffix = PromptComposer.suffix(protectedSuffix, tools: tools)
        let bare = count(ChatTemplates.sanitize(side) + suffix)
        return { text in max(0, count(ChatTemplates.sanitize(side + PromptComposer.separator + text) + suffix) - bare) }
    }

    /// The window start and memory block a prompt settles on (4.1: `H` takes `mem` out, and `mem` depends on where the window starts).
    /// `roomBase` is the room for the messages before the memory block (`n − sys − tools − R − T`); `newest` the tokens of the newest exchange,
    /// which the block may never take the room of (4.2). `snapshot` is the part the last prompt carried: it is kept while the first exchange
    /// of the window is the one it was built for. With Auto-compact off, or no row to cut at, there is no block and the start is the
    /// window's alone.
    func settleMemory(conversation: [ChatMessage], counts: [Int], hint: Int, protectFrom: Int?, roomBase: Int, newest: Int,
                      snapshot: MemoryPart?, cost: (String) -> Int) -> (start: Int, part: MemoryPart) {
        let roles = conversation.map(\.role)
        func startFor(_ mem: Int) -> Int {
            HistoryWindow.start(roles: roles, tokens: counts, room: max(0, roomBase - mem), startHint: hint, protectFrom: protectFrom)
        }
        guard let memory, memory.enabled else { return (startFor(0), .empty) }
        func partFor(_ start: Int) -> MemoryPart {
            // A newest user message with no row yet (the camera pre-decode's, built before the turn is saved) is the row the turn will get: after
            // every note, so it shows the block the turn will show and the state it leaves is the turn's prefix.
            guard conversation.indices.contains(start), let seq = conversation[start].seq ?? (start == conversation.count - 1 && conversation[start].role == .user ? Int64.max : nil) else { return .empty }
            if let snapshot, snapshot.firstVerbatimSeq == seq { return snapshot }
            let block = ContextAssembler.block(entries: memory.entries, facts: memory.facts, firstVerbatimSeq: seq, allowed: roomBase - newest, cost: cost)
            return MemoryPart(firstVerbatimSeq: seq, block: block, tokens: block.isEmpty ? 0 : cost(block.text))
        }
        let settled = ContextAssembler.settle(initial: snapshot?.tokens ?? 0, limit: conversation.count, start: startFor, memory: { partFor($0).tokens })
        return (settled.start, partFor(settled.start))
    }

    /// The oldest exchange the window keeps when the cells were lost (a launch, a reload, a warning): every exchange a note covers leaves and
    /// the tail is the exchanges no note covers, never less than the newest (4.4, step-form prompt). `from` is the window start otherwise.
    func stepFormStart(conversation: [ChatMessage], from: Int) -> Int {
        guard let memory, memory.enabled else { return from }
        let users = conversation.indices.filter { conversation[$0].role == .user && $0 >= from }
        guard users.count > 1 else { return from }
        var lastSeqs: [Int64?] = []
        for (i, u) in users.enumerated() { lastSeqs.append(conversation[(i + 1 < users.count ? users[i + 1] : conversation.count) - 1].seq) }
        let covered = min(ContextAssembler.coveredExchanges(lastSeqs: lastSeqs, coveredThrough: memory.coveredThrough), users.count - 1)
        return covered > 0 ? users[covered] : from
    }

    /// A note written after the prompt was built that now has a place in it (4.4, in place: "a note not ready yet joins when it is written"): the
    /// block for the window's first exchange, read from the store as it is now, shows entries the prompt's block does not.
    func memoryIsStale(conversation: [ChatMessage], start: Int, window n: Int, newest: Int, terms: (system: Int, rules: Int, tools: Int, reply: Int, template: Int)) -> Bool {
        guard let memory, memory.enabled, let part = memoryPart, conversation.indices.contains(start), let seq = conversation[start].seq else { return false }
        let rules = Array(alwaysRuleTexts.prefix(ruleSelection(window: n)))
        let cost = memoryCost(persona: persona, rules: rules, tools: promptTools.map(\.forLocal), count: tokenCounter)
        let roomBase = n - terms.system - terms.rules - terms.tools - terms.reply - terms.template
        let now = ContextAssembler.block(entries: memory.entries, facts: memory.facts, firstVerbatimSeq: seq, allowed: roomBase - newest, cost: cost)
        return part.firstVerbatimSeq == seq && now != part.block && !now.isEmpty
    }
}
