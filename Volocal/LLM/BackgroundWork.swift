import Foundation

private let logger = VLog.logger("llm")

/// The state of the background work of the local model (context plan 4.4): what C01 proved for the loaded model, the measured reading
/// speed, the step in progress. The provider drives it; the idle scheduler's jobs (`PrewarmJob`, `BuildReadJob`) call the provider.
@MainActor
final class BackgroundWork {
    /// What C01 proved for the loaded model; nil when nothing is proven (then nothing is built; the prewarm needs no mechanism).
    private(set) var calibration: ContextCalibration.Model?
    private(set) var mechanism: BuildMechanism?

    /// Set by the pipeline: the conversation as the next turn sends it, and whether every exchange in it is final.
    var messages: (() -> [ChatMessage])?
    var exchangesFinal: () -> Bool = { true }
    /// Counts every change of the history; the rendered prompts the jobs poll for are cached on it (and on what else a prompt depends on).
    var revision: () -> Int = { 0 }
    var targetCache: (key: Int, value: (target: JobTarget, windowStart: Int, memory: MemoryPart)?)?
    /// The memory block of the prompt each rendered target holds, by the target's key: the swap makes it the part the live prompt carries (4.4).
    var boundaryMemory: [Int: MemoryPart] = [:]
    /// `b`: the measured break time per exchange of this conversation (`IdleWork.breaks`).
    var breakSeconds: () -> Double? = { nil }

    // The measured prefill speed `v`: tokens read over the time the reads took, since the load. It exists from the first prompt read.
    private(set) var readCells = 0
    private var readMs = 0.0
    var readSpeed: Double? { readMs > 0 && readCells > 0 ? Double(readCells) / (readMs / 1000) : nil }

    /// The step in progress (its window start is fixed until it is swapped or dropped), and a step the harness asked for.
    var current: BuildStep?
    var forcedLeaving: Int?
    /// The size the second context was last created for (mechanism 3) and whether the fit check refused it at the last trigger.
    var secondCells = 0
    var secondRefused = false

    /// What the build in progress has cost so far (reset at the swap): the cells it read, the time the reads took, the most the app's
    /// footprint reached while it was in place.
    private(set) var buildCells = 0
    private(set) var buildReadMs = 0.0
    private(set) var buildFootprintMB = 0.0
    private(set) var lastBuild: [String: Any]?

    // Counters for the harness and the tests.
    private(set) var swaps = 0
    private(set) var inPlaceRewrites = 0
    private(set) var lastSwap: JobSwapReport?
    private(set) var lastPlan: CompactionStep.Plan?
    private(set) var lastStepPath: StepPath?

    func configure(_ model: ContextCalibration.Model?) {
        calibration = model
        mechanism = model?.buildMechanism
        resetBuild()
        readCells = 0; readMs = 0
        swaps = 0; inPlaceRewrites = 0; lastSwap = nil; lastPlan = nil; lastStepPath = nil
    }

    func noteRead(cells: Int, ms: Double) {
        guard cells > 0, ms > 0 else { return }
        readCells += cells; readMs += ms
    }

    /// How far the build's read has come (`done` of `total` cells of its target), nil when none is being read: what a stop request finds the job at.
    private(set) var progress: (done: Int, total: Int)?
    func noteProgress(_ p: JobProgress) { progress = p.complete ? nil : (p.done, p.total) }
    func resetBuild() { progress = nil; current = nil; forcedLeaving = nil; secondCells = 0; secondRefused = false; buildCells = 0; buildReadMs = 0; buildFootprintMB = 0 }

    func noteBuildRead(cells: Int, ms: Double, footprintMB: Double) {
        buildCells += cells; buildReadMs += ms; buildFootprintMB = max(buildFootprintMB, footprintMB)
    }

    func noteSwap(_ r: JobSwapReport) {
        swaps += 1; lastSwap = r
        lastBuild = ["cellsRead": buildCells, "readMs": buildReadMs, "footprintMB": buildFootprintMB, "buildTokens": current?.plan.build ?? NSNull(),
                     "k": current?.plan.k ?? NSNull(), "leaving": current?.plan.leaving ?? NSNull(), "forced": current?.forced ?? false]
        resetBuild()
    }
    func noteInPlace() { inPlaceRewrites += 1; resetBuild() }
    func notePlan(_ p: CompactionStep.Plan, path: StepPath) { lastPlan = p; lastStepPath = path }

    var json: [String: Any] {
        var o: [String: Any] = [
            "mechanism": mechanism?.rawValue ?? NSNull(), "mechanismLabel": mechanism?.label ?? NSNull(),
            "swapWay": mechanism != nil ? (calibration?.swapWayProven.rawValue ?? NSNull()) : NSNull(),
            "readCells": readCells, "readTokensPerSecond": readSpeed ?? NSNull(), "swaps": swaps, "inPlaceRewrites": inPlaceRewrites,
            "stepInProgress": current != nil, "forced": forcedLeaving ?? NSNull(),
        ]
        if let p = lastPlan {
            o["plan"] = ["due": p.due, "leaving": p.leaving, "build": p.build, "k": p.k ?? NSNull(), "threshold": p.threshold, "path": lastStepPath?.rawValue ?? NSNull()] as [String: Any]
        }
        o["build"] = ["cellsRead": buildCells, "readMs": buildReadMs, "footprintMB": buildFootprintMB] as [String: Any]
        if let b = lastBuild { o["lastBuild"] = b }
        if let s = lastSwap { o["lastSwap"] = ["way": s.way.rawValue, "ms": s.ms, "entries": s.entries, "positions": s.positions] as [String: Any] }
        return o
    }
}

// MARK: - The provider's side of the jobs

extension LocalLlamaProvider: BackgroundEngine {
    /// The tokens of each message in the conversation as the window sees them, and the groups the arithmetic works on: an exchange is
    /// a user message and everything up to the next one.
    private struct Window {
        var start: Int
        var starts: [Int]            // message index where each exchange of the window starts
        var exchangeTokens: [Int]
        var history: Int
        var conversation: [ChatMessage]
    }

    /// The window as the next turn would hold it now: the start the last turn used (the hint), the exchanges after it, their tokens.
    /// The live conversation as a turn would send it: older images collapsed to text. nil with an image and no projector (a turn would
    /// load it; nothing is read ahead for that).
    private func liveConversation() -> [ChatMessage]? {
        guard let conversation = background.messages?() else { return nil }
        guard conversation.contains(where: { !$0.images.isEmpty }) else { return conversation }
        return isVisionLoaded ? ImageHistory.collapseOlder(conversation) : nil
    }

    func configureJobs(_ ctx: LlamaContext) {
        if background.calibration?.systemTrimAccepted == false { ctx.trim.refuse() }   // C01 found the trim refused: the system and rolling checkpoints, as the hybrid models have them
    }

    private func currentWindow(_ ctx: LlamaContext) async -> Window? {
        guard let conversation = liveConversation(), conversation.count >= 2, conversation.last?.role == .assistant else { return nil }
        let costs = await ctx.imageCosts(conversation.flatMap(\.images))
        let counts = await ContextBudget.messageTokens(conversation, tokenizer: tokenizerID, imageTokens: { m in m.images.reduce(0) { $0 + (costs[$1.id] ?? LlamaContext.imageFallbackTokens) } },
                                                       count: { await ctx.tokenCount($0) })
        var start = 0
        if historyStart > 0, historyStart < conversation.count, historyAnchor == "\(conversation[historyStart].role)|\(conversation[historyStart].content)" { start = historyStart }
        let users = conversation.indices.filter { $0 >= start && conversation[$0].role == .user }
        guard !users.isEmpty else { return nil }
        var tokens: [Int] = []
        for (i, s) in users.enumerated() {
            let end = i + 1 < users.count ? users[i + 1] : conversation.count
            tokens.append(counts[s..<end].reduce(0, +))
        }
        return Window(start: start, starts: users, exchangeTokens: tokens, history: tokens.reduce(0, +), conversation: conversation)
    }

    /// Everything the arithmetic of 4.4 reads, measured now: the budget terms, the window and its exchanges, and `e`, `v`, `b`.
    private struct StepInputs {
        var window: Window
        var budget: ContextBudget
        var fixed: Int
        var free: Int
        var exchange: Double
        var measurements: StepMeasurements?
        /// The tokens the notes of the exchanges that are covered add to the memory block, on the first covered exchange (the rest 0): the sum is what a
        /// step moves into the block (4.4: `B` carries the memory block as it will be). Empty with Auto-compact off or no note ready.
        var notes: [Int] = []
    }

    private func stepInputs(_ ctx: LlamaContext, window: Int? = nil) async -> StepInputs? {
        guard let w = await currentWindow(ctx) else { return nil }
        let snap = await budgetSnapshot(window: window)
        guard snap.measured else { return nil }
        let b = snap.budget
        let e = Double(w.history) / Double(w.exchangeTokens.count)
        var m: StepMeasurements?
        if let v = background.readSpeed, let breakSeconds = background.breakSeconds(), breakSeconds > 0 {
            m = StepMeasurements(exchange: e, readSpeed: v, breakSeconds: breakSeconds)
        }
        return StepInputs(window: w, budget: b, fixed: b.system + b.rules + b.tools + b.template + b.memory, free: b.historyRoom - w.history, exchange: e, measurements: m,
                          notes: coveredNotes(w, budget: b))
    }

    /// The exchanges of the window a note covers (from the oldest), and what their notes add to the memory block when they leave (4.4).
    private func coveredNotes(_ w: Window, budget b: ContextBudget) -> [Int] {
        guard let memory, memory.enabled else { return [] }
        let users = w.starts
        var lastSeqs: [Int64?] = []
        for (i, u) in users.enumerated() { lastSeqs.append(w.conversation[(i + 1 < users.count ? users[i + 1] : w.conversation.count) - 1].seq) }
        let covered = min(ContextAssembler.coveredExchanges(lastSeqs: lastSeqs, coveredThrough: memory.coveredThrough), users.count - 1)
        guard covered > 0, let seq = w.conversation[users[covered]].seq else { return [] }
        let rules = Array(alwaysRuleTexts.prefix(ruleSelection(window: b.window)))
        let cost = memoryCost(persona: persona, rules: rules, tools: promptTools.map(\.forLocal), count: tokenCounter)
        let roomBase = b.window - b.system - b.rules - b.tools - b.reply - b.template
        let newest = w.exchangeTokens.last ?? 0
        let after = ContextAssembler.block(entries: memory.entries, facts: memory.facts, firstVerbatimSeq: seq, allowed: roomBase - newest, cost: cost)
        let tokens = after.isEmpty ? 0 : cost(after.text)
        return [max(0, tokens - b.memory)] + Array(repeating: 0, count: covered - 1)
    }

    /// Bytes the build's own checkpoints add (4.4: the checkpoints of two sequences are in the fit check): a model that cannot trim takes the system
    /// and rolling checkpoints on the build's sequence too, each as large as the live ones.
    private func buildCheckpointBytes(_ ctx: LlamaContext) async -> UInt64 {
        guard !ctx.trimsInPlace else { return 0 }
        return UInt64(await ctx.liveCheckpointBytes)
    }

    /// The plan for `path` over the inputs. The second context's memory is checked at this moment (`MemoryEstimator`); refused, the trigger
    /// is the shared-cell bound and the build runs in the second sequence of the same context (4.4).
    private func stepPlan(_ ctx: LlamaContext, _ i: StepInputs, path: StepPath) async -> CompactionStep.Plan? {
        // In place and remote need only `e` (due when `free < e`, `B` is 0); the rebuild paths need `v` and `b` too.
        guard let m = i.measurements ?? (path == .inPlace || path == .remote ? StepMeasurements(exchange: i.exchange, readSpeed: 0, breakSeconds: 0) : nil) else { return nil }
        var plan = CompactionStep.plan(path: path, free: i.free, fixed: i.fixed, exchanges: i.window.exchangeTokens, notes: i.notes, m)
        if path == .secondContext {
            let cells = plan.build + Int((plan.k.map { Double($0) * i.exchange } ?? i.exchange).rounded(.up))
            background.secondCells = cells
            let fits = MemoryEstimator.fitsBuild(extraBytes: MemoryEstimator.buildContextBytes(geometry: loadedGeometry, params: loadedParams, cells: cells) + (await buildCheckpointBytes(ctx)),
                                                 footprint: MemoryBudget.footprint())
            background.secondRefused = !fits
            if !fits { plan = CompactionStep.plan(path: .sharedCells, free: i.free, fixed: i.fixed, exchanges: i.window.exchangeTokens, notes: i.notes, m) }
        }
        return plan
    }

    /// The step that is due, or the one in progress; nil when none (4.4: the arithmetic over the measured quantities).
    func buildStep() async -> BuildStep? {
        guard let ctx = llamaContext, background.mechanism != nil, !isInactive, !isBackgrounded, !isGenerating, prefixReuseEnabled else { return nil }
        if var cur = background.current {
            // In progress: the window start stays where the step put it. Its message may have moved (older rows restored in front).
            if let conversation = liveConversation(), let anchor = cur.anchor {
                if conversation.indices.contains(cur.keepFrom), "\(conversation[cur.keepFrom].role)|\(conversation[cur.keepFrom].content)" == anchor { return cur }
                guard let i = conversation.firstIndex(where: { "\($0.role)|\($0.content)" == anchor }) else { background.resetBuild(); return nil }
                cur.keepFrom = i
                background.current = cur
                return cur
            }
            return cur
        }
        guard let mech = background.mechanism, let i = await stepInputs(ctx) else { return nil }
        let w = i.window
        let count = w.exchangeTokens.count
        func keep(_ leaving: Int) -> (Int, String?) {
            let at = w.starts[min(max(0, leaving), count - 1)]
            return (at, "\(w.conversation[at].role)|\(w.conversation[at].content)")
        }
        // The harness asked for a step now (`side_build`): the exchanges that leave are the ones it named.
        if let forced = background.forcedLeaving {
            guard count >= 2 else { return nil }
            let leaving = min(max(1, forced), count - 1)
            let kept = i.fixed + w.exchangeTokens[leaving...].reduce(0, +)
            if mech == .secondContext { background.secondCells = kept + Int(i.exchange.rounded(.up)) }   // the build and one exchange landing
            let (at, anchor) = keep(leaving)
            let step = BuildStep(path: StepPath(mech), plan: CompactionStep.Plan(due: true, leaving: leaving, build: mech == .inPlace ? 0 : kept, k: nil, threshold: 0),
                                 keepFrom: at, anchor: anchor, forced: true)
            background.current = step
            return step
        }
        let path = StepPath(mech)
        guard var plan = await stepPlan(ctx, i, path: path) else { return nil }
        background.notePlan(plan, path: path)
        if path == .inPlace, !plan.due, memoryIsStale(conversation: w.conversation, start: w.start, window: i.budget.window, newest: w.exchangeTokens.last ?? 0,
                                                      terms: (i.budget.system, i.budget.rules, i.budget.tools, i.budget.reply, i.budget.template)) {
            plan = CompactionStep.Plan(due: true, leaving: 0, build: 0, k: nil, threshold: plan.threshold)   // nothing leaves: the new notes join the block
        }
        guard plan.due, plan.leaving > 0 || path == .inPlace else { return nil }
        let (at, anchor) = keep(plan.leaving)
        let step = BuildStep(path: StepPath(mech), plan: plan, keepFrom: at, anchor: anchor)
        background.current = step
        logger.info("[bg] step due path=\(path.rawValue) leaving=\(plan.leaving) build=\(plan.build) k=\(plan.k.map(String.init) ?? "-") free=\(i.free) threshold=\(Int(plan.threshold)) e=\(Int(i.exchange)) v=\(Int(i.measurements?.readSpeed ?? 0)) b=\(String(format: "%.1f", i.measurements?.breakSeconds ?? 0))")
        return step
    }

    /// The numbers of the arithmetic now (harness `bg_fill`): `H`, the fixed blocks, the exchanges of the window, `v` and `b`, and the
    /// path of the loaded model's mechanism.
    func stepNumbers() async -> (historyRoom: Int, fixed: Int, exchanges: [Int], measurements: StepMeasurements?, path: StepPath)? {
        guard let ctx = llamaContext, let i = await stepInputs(ctx) else { return nil }
        return (i.budget.historyRoom, i.fixed, i.window.exchangeTokens, i.measurements, background.mechanism.map(StepPath.init) ?? .remote)
    }

    /// The arithmetic of 4.4 over what is measured now, with nothing changed (harness `step_state`): the inputs, and the plan for `path`
    /// (the loaded model's mechanism by default; `remote` runs it with `B` = 0 over the remote window `window`).
    func stepReport(path: StepPath?, window: Int? = nil) async -> [String: Any] {
        guard let ctx = llamaContext else { return ["error": "no model loaded"] }
        guard let i = await stepInputs(ctx, window: window) else { return ["error": "no conversation window (needs a finished exchange)"] }
        let chosen = path ?? background.mechanism.map(StepPath.init) ?? .remote
        var o: [String: Any] = [
            "path": chosen.rawValue, "n": i.budget.window, "H": i.budget.historyRoom, "h": i.window.history, "free": i.free, "fixed": i.fixed,
            "exchanges": i.window.exchangeTokens.count, "exchangeTokens": i.window.exchangeTokens, "e": i.exchange, "windowStart": i.window.start,
            "v": i.measurements?.readSpeed ?? NSNull(), "b": i.measurements?.breakSeconds ?? NSNull(),
        ]
        if let plan = await stepPlan(ctx, i, path: chosen) {
            o["plan"] = ["due": plan.due, "leaving": plan.leaving, "build": plan.build, "k": plan.k ?? NSNull(), "threshold": plan.threshold, "path": chosen.rawValue] as [String: Any]
        }
        return o
    }

    // MARK: Targets

    /// The prompt the next turn starts with, up to the user's text, for the conversation as it is now (4.4): the next prompt rendered with
    /// two different user texts by the render a real turn uses; the boundary of the two is what a prewarm or a build reads.
    private func boundaryTarget(hint explicit: Int?, finalOnly: Bool = false) async -> (target: JobTarget, windowStart: Int, memory: MemoryPart)? {
        guard let ctx = llamaContext, let source = background.messages, !isInactive, !isBackgrounded, prefixReuseEnabled else { return nil }
        _ = source
        var h = Hasher()
        h.combine(background.revision()); h.combine(persona); h.combine(protectedSuffix); h.combine(alwaysRuleTexts); h.combine(promptTools.map(\.name))
        h.combine(template.id); h.combine(thinking.rawValue); h.combine(explicit); h.combine(finalOnly); h.combine(finalOnly && !background.exchangesFinal())
        h.combine(historyStart); h.combine(historyAnchor); h.combine(ctx.contextSize); h.combine(sampling.maxTokens); h.combine(lastTemplateTokens)
        h.combine(isVisionLoaded); h.combine(prefixReuseEnabled)
        h.combine(memory?.version ?? -1); h.combine(memory?.enabled ?? false); h.combine(memoryPart?.firstVerbatimSeq)
        let cacheKey = h.finalize()
        if let c = background.targetCache, c.key == cacheKey { return c.value }
        let value = await renderBoundary(ctx, hint: explicit, finalOnly: finalOnly)
        background.targetCache = (cacheKey, value)
        if let value { background.boundaryMemory = [value.target.key: value.memory] }
        return value
    }

    private func renderBoundary(_ ctx: LlamaContext, hint explicit: Int?, finalOnly: Bool) async -> (target: JobTarget, windowStart: Int, memory: MemoryPart)? {
        guard var conversation = liveConversation(), conversation.contains(where: { $0.role == .user }), conversation.last?.role == .assistant else { return nil }
        let template = self.template, thinking = self.thinking
        // The build reads only final exchanges (4.4): the one still being spoken is read after it becomes final.
        if finalOnly, !background.exchangesFinal() {
            guard let last = conversation.lastIndex(where: { $0.role == .user }), last > 0 else { return nil }
            conversation = Array(conversation[..<last])
            guard conversation.contains(where: { $0.role == .user }), conversation.last?.role == .assistant else { return nil }
        }
        conversation.append(ChatMessage(role: .user, content: PrewarmBoundary.userTextA))
        let renderTools = promptTools.map(\.forLocal)
        let hasToolHistory = conversation.contains { $0.role == .tool || !$0.toolCalls.isEmpty || $0.toolCallText != nil }
        let format: (any ToolFormat)? = (!renderTools.isEmpty || hasToolHistory) ? toolFormat() : nil
        let tooling: ToolPrompt? = format.map { ToolPrompt(format: $0, tools: renderTools) }
        let costs = await ctx.imageCosts(conversation.flatMap(\.images))
        func imageTokens(_ m: ChatMessage) -> Int { m.images.reduce(0) { $0 + (costs[$1.id] ?? LlamaContext.imageFallbackTokens) } }
        let counts = await ContextBudget.messageTokens(conversation, tokenizer: tokenizerID, imageTokens: imageTokens, count: { await ctx.tokenCount($0) })
        var hint = 0
        if let explicit { hint = explicit }
        else if historyStart > 0, historyStart < conversation.count, historyAnchor == "\(conversation[historyStart].role)|\(conversation[historyStart].content)" { hint = historyStart }
        // The budget terms exactly as a turn computes them (`run`), with nothing prefixed and no continuation.
        // What the prewarm may read: the newest exchange (measured), never the window.
        let lastUser = conversation.indices.dropLast().last(where: { conversation[$0].role == .user }) ?? 0
        // The newest exchange's own messages and the framing of the user message that follows it, each at the measured framing per message.
        let exchangeMessages = conversation.count - 1 - lastUser
        let exchangeTokens = counts[lastUser..<(conversation.count - 1)].reduce(0, +) + (exchangeMessages + 1) * (await perMessageTemplateTokens() ?? 0)
        let rulesList = Array(alwaysRuleTexts.prefix(ruleSelection(window: ctx.contextSize)))
        let sysText = ChatTemplates.sanitize(rulesList.isEmpty ? persona : persona + PromptComposer.separator + RulesBlock.render(rulesList))
            + PromptComposer.suffix(protectedSuffix, tools: renderTools)
        let sysTokens = await ctx.tokenCount(sysText)
        let toolTokens = await renderedToolTokens(renderTools, system: sysText, ctx: ctx)
        let params = sampling
        let replyReserve = ContextBudget.replyReserve(params, thinking: thinking)
        // The window and the memory block it brings settle together, as a turn does; the build adopts the block it was rendered with at the swap.
        let newestExchange = counts[lastUser..<(conversation.count - 1)].reduce(0, +)
        let memCost = memoryCost(persona: persona, rules: rulesList, tools: renderTools, count: tokenCounter)
        var settledMemory = MemoryPart.empty
        func buildPrompt(room: Int) async -> Assembled {
            let settled = settleMemory(conversation: conversation, counts: counts, hint: hint, protectFrom: ImageHistory.newestImageIndex(conversation),
                                       roomBase: room, newest: newestExchange, snapshot: explicit == nil ? memoryPart : nil, cost: memCost)
            settledMemory = settled.part
            return await Self.assemble(
                conversation: conversation, counts: counts, hint: settled.start, room: max(0, room - settled.part.tokens), persona: persona, rules: rulesList,
                memory: settled.part.block.part, protectedSuffix: protectedSuffix,
                renderTools: renderTools, tooling: tooling, template: template, thinking: thinking, onWindow: { _, _ in },
                reserve: { replyReserve + toolTokens },
                imageTokens: { costs[$0.id] ?? LlamaContext.imageFallbackTokens },
                fit: { await ctx.fitPrompt($0, reserve: $1) },
                limit: ctx.contextSize - replyReserve,
                promptTokens: { await ctx.promptTokenCount($0, addSpecial: template.addSpecial(forRendered: $0)) })
        }
        // As a turn does (`run`): while the fitter drops turns the window kept, the window is chosen again with the template tokens this
        // prompt measured (kept local here: a job never writes turn state).
        var templateTokens = lastTemplateTokens
        let room = max(0, ctx.contextSize - sysTokens - toolTokens - replyReserve - templateTokens)
        var built = await buildPrompt(room: room)
        var usedRoom = room
        while built.fit.droppedTurns > 0 {
            var extraTokens = 0
            for t in built.fit.turns where !t.sizeExtra.isEmpty { extraTokens += await ctx.tokenCount(t.sizeExtra) }
            let keptSum = built.fit.turns.map { built.windowStart + $0.source }.filter { counts.indices.contains($0) }.reduce(0) { $0 + counts[$1] }
            templateTokens = max(0, built.tokens - sysTokens - toolTokens - settledMemory.tokens - keptSum - extraTokens)
            let next = max(0, ctx.contextSize - sysTokens - toolTokens - replyReserve - templateTokens)
            guard next < usedRoom else { break }
            usedRoom = next
            built = await buildPrompt(room: next)
        }
        guard built.rendered.last?.role == .user else { return nil }
        var other = built.rendered
        other[other.count - 1].content = PrewarmBoundary.userTextB
        let promptB = template.render(other, addGenerationPrompt: true, thinking: thinking, tooling: tooling)
        let prefix = PrewarmBoundary.commonPrefix(built.prompt, promptB)
        guard !prefix.isEmpty else { return nil }
        let hints = ctx.trimsInPlace ? PrefixHints() : Self.prefixHints(template: template, rendered: built.rendered, thinking: thinking, tooling: tooling)
        let target = JobTarget(renderA: built.prompt, renderB: promptB, prefixText: prefix, addSpecial: template.addSpecial(forRendered: built.prompt),
                               images: built.rendered.flatMap(\.images), hints: hints, readLimit: finalOnly ? nil : exchangeTokens)
        return (target, built.windowStart, settledMemory)
    }

    func prewarmTarget() async -> JobTarget? { await boundaryTarget(hint: nil)?.target }

    func buildTarget(_ step: BuildStep) async -> JobTarget? { await boundaryTarget(hint: step.keepFrom, finalOnly: true)?.target }

    // MARK: Running

    func attach(stop: IdleStop) {
        guard let ctx = llamaContext else { return }
        ctx.jobStop.clear()
        // A cancel (Reset, a stopped reply) leaves the abort flag set until the next turn starts; background work starts in a break, with no turn in
        // flight, so that abort is old news and must not refuse every job step until the next turn (the suspend of an inactive app stays).
        ctx.cancelState.beginJobs()
        stop.onRequest { ctx.jobStop.set() }
    }

    func advance(_ lane: JobLane, _ target: JobTarget) async throws -> JobProgress {
        await rebuildContextIfFailed()   // a backend in error state is rebuilt before a job decodes on it
        guard var ctx = llamaContext, !isInactive else { throw JobError.noLane }
        if lane == .build, background.mechanism == .secondContext {
            // Refused at the trigger, or no longer fitting: the build is read in the second sequence of the same context (shared cells).
            let want = background.secondCells
            if !background.secondRefused, want > 0,
               MemoryEstimator.fitsBuild(extraBytes: MemoryEstimator.buildContextBytes(geometry: loadedGeometry, params: loadedParams, cells: want) + (await buildCheckpointBytes(ctx)),
                                         footprint: MemoryBudget.footprint()) {
                _ = try await ctx.jobEnsureSecondContext(cells: want)
            } else if !(await ctx.jobHasSecondContext) {
                background.secondRefused = true
                if !MemoryEstimator.fitsBuild(extraBytes: await buildCheckpointBytes(ctx), footprint: MemoryBudget.footprint()) { var p = JobProgress(); p.noRoom = true; return p }
            }
        } else if lane == .build, !MemoryEstimator.fitsBuild(extraBytes: await buildCheckpointBytes(ctx), footprint: MemoryBudget.footprint()) {
            var p = JobProgress(); p.noRoom = true; return p   // the build's checkpoints do not fit beside what the app holds
        }
        // A step that failed on a backend in error state: the context is rebuilt and the step goes again once, on the new context.
        let p = try await RecoveredRead.run(read: { try await ctx.jobAdvance(lane, target: target, maxChunks: 1) }, failedBackend: { ctx.cancelState.hasFailed }, recover: {
            let dead = ctx
            await rebuildContextIfFailed()
            guard let fresh = llamaContext, fresh !== dead, !fresh.cancelState.hasFailed else { return false }
            ctx = fresh
            if lane == .build, background.mechanism == .secondContext, !background.secondRefused, background.secondCells > 0 { _ = try? await fresh.jobEnsureSecondContext(cells: background.secondCells) }
            return true
        })
        background.noteRead(cells: p.cellsRead, ms: p.ms)
        if lane == .build { background.noteProgress(p); background.noteBuildRead(cells: p.cellsRead, ms: p.ms, footprintMB: MemoryBudget.mb(MemoryBudget.footprint())) }
        if llamaContext === ctx { MemoryBudget.llmCheckpointBytes = UInt64(await ctx.checkpointBytes) }
        return p
    }

    func swapBuild(_ step: BuildStep, _ target: JobTarget) async throws -> JobSwapReport? {
        let turn = turnSeq
        guard let ctx = llamaContext, let report = try await ctx.jobSwap(target: target) else { return nil }
        // The next turn's window starts where the build's does, so its prompt is the swapped one plus the new message. A turn that started
        // during the await computed its own window: it is left alone.
        if turn == turnSeq {
            historyStart = step.keepFrom; historyAnchor = step.anchor
            if let part = background.boundaryMemory[target.key] { memoryPart = memory?.enabled == true ? part : nil }
        }
        background.noteSwap(report)
        if llamaContext === ctx { MemoryBudget.llmCheckpointBytes = UInt64(await ctx.checkpointBytes) }
        logger.info("[bg] swapped way=\(report.way.rawValue) ms=\(String(format: "%.1f", report.ms)) entries=\(report.entries) window_start=\(step.keepFrom)")
        return report
    }

    func rewriteInPlace(_ step: BuildStep, _ target: JobTarget) async throws -> Bool {
        let turn = turnSeq
        guard let ctx = llamaContext, try await ctx.jobRewriteInPlace(target: target) != nil else { return false }
        if turn == turnSeq {
            historyStart = step.keepFrom; historyAnchor = step.anchor
            if let part = background.boundaryMemory[target.key] { memoryPart = memory?.enabled == true ? part : nil }
        }
        background.noteInPlace()
        logger.info("[bg] rewritten in place window_start=\(step.keepFrom)")
        return true
    }

    func discardBuild() async {
        background.resetBuild()
        await llamaContext?.discardJobs()
    }

    /// The model, persona, context or conversation changed: the build is dropped (4.5).
    func dropBackgroundState() {
        background.resetBuild()
        if let ctx = llamaContext { trackContextWork(Task { await ctx.shedBuild() }) }
    }
}
