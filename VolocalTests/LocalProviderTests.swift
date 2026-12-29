import XCTest
@testable import Volocal

/// A07: LLMBackend protocol, LocalLlamaProvider (events, prefix reuse, checkpoints, hot swap) and the
/// pipeline's event handling. Real-model tests run ON the iPhone against the app container's models.
@MainActor
final class LocalProviderTests: XCTestCase {
    private func modelPath() throws -> String {
        try XCTUnwrap(ModelRegistry.llmModelPath, "Volocal v3 GGUF missing from the app container")
    }

    private func devModel(_ file: String) throws -> String {
        let p = ModelRegistry.modelsDirectory.appendingPathComponent("dev/\(file)").path
        guard FileManager.default.fileExists(atPath: p) else { throw XCTSkip("dev model \(file) not fetched (scripts/fetch-dev-models.sh)") }
        return p
    }

    private func provider(_ path: String, seed: UInt32? = 7, nCtx: Int? = nil) async throws -> LocalLlamaProvider {
        let p = LocalLlamaProvider()
        var o = LlamaLoadOptions(); o.seed = seed
        if let nCtx { o.params.nCtx = nCtx }
        try await p.loadModel(path: path, options: o)
        var s = SamplingParams.voiceDefault
        s.temperature = 0; s.topK = 1; s.maxTokens = 24
        p.setSampling(s)
        p.persona = "You are terse. Answer in one short sentence."
        return p
    }

    private func reply(_ p: LocalLlamaProvider, _ history: inout [ChatMessage], _ user: String) async throws -> String {
        history.append(ChatMessage(role: .user, content: user))
        var out = ""
        for try await e in p.streamResponse(messages: history, params: p.sampling) {
            if case .token(let t) = e { out += t }
        }
        let clean = out.trimmingCharacters(in: .whitespacesAndNewlines)
        history.append(ChatMessage(role: .assistant, content: clean))
        return clean
    }

    private let prompts = ["Hi, my name is Sam.", "What is a good name for a goldfish?", "Tell me one fun fact about the moon.", "What was my name again?"]

    // MARK: HistoryWindow (pure)

    func testHistoryWindowKeepsEverythingThatFitsTheRoom() {
        let roles: [ChatMessage.Role] = [.user, .assistant, .user]
        XCTAssertEqual(HistoryWindow.start(roles: roles, tokens: [10, 10, 10], room: 30), 0)
        XCTAssertEqual(HistoryWindow.start(roles: roles, tokens: [10, 10, 10], room: 1_000_000), 0, "nothing but the room limits the window")
    }

    func testHistoryWindowDropsTheFewestOldestWholeTurnsAndStaysPut() {
        // 8 turns of 10 tokens each.
        var roles: [ChatMessage.Role] = []
        for _ in 0..<7 { roles += [.user, .assistant] }
        roles.append(.user)   // 7 answered turns + the new user message
        let tokens = [Int](repeating: 10, count: roles.count)
        // Room for 55 tokens: the newest five whole-ish turns (4 exchanges of 20 + the new message = 90 > 55; 2 exchanges + new = 50).
        let s1 = HistoryWindow.start(roles: roles, tokens: tokens, room: 55)
        XCTAssertEqual(roles[s1], .user)
        XCTAssertEqual(s1 % 2, 0, "whole turns only")
        XCTAssertEqual(tokens[s1...].reduce(0, +), 50, "the fewest oldest exchanges leave: the window is cut only by the room, no slack")
        // One more exchange does not fit any more: the start moves by exactly one exchange.
        let roles2 = roles + [.assistant, .user]
        let tokens2 = [Int](repeating: 10, count: roles2.count)
        XCTAssertEqual(HistoryWindow.start(roles: roles2, tokens: tokens2, room: 55, startHint: s1), s1 + 2)
        // With room for the longer window the start stays where it was: the prefix did not move.
        XCTAssertEqual(HistoryWindow.start(roles: roles2, tokens: tokens2, room: 70, startHint: s1), s1)
    }

    func testHistoryWindowNewestTurnAlwaysKept() {
        let roles: [ChatMessage.Role] = [.user, .assistant, .user, .assistant, .user]
        XCTAssertEqual(HistoryWindow.start(roles: roles, tokens: [50, 50, 50, 50, 50], room: 150), 2, "an exchange and the new message fit")
        // A single oversized newest message is still kept (the fitter truncates it).
        XCTAssertEqual(HistoryWindow.start(roles: [.user], tokens: [5000], room: 100), 0)
        XCTAssertEqual(HistoryWindow.start(roles: [.user, .assistant, .user], tokens: [10, 10, 5000], room: 100), 2)
    }

    func testHistoryWindowStaleHintAfterReset() {
        XCTAssertEqual(HistoryWindow.start(roles: [.user], tokens: [5], room: 100, startHint: 12), 0)
    }

    func testCheckpointHashIsPrefixSpecific() {
        let t: [Int32] = [1, 2, 3, 4, 5]
        XCTAssertEqual(StateCheckpoint.hash(t, count: 3), StateCheckpoint.hash([1, 2, 3, 9, 9], count: 3))
        XCTAssertNotEqual(StateCheckpoint.hash(t, count: 3), StateCheckpoint.hash(t, count: 4))
        XCTAssertNotEqual(StateCheckpoint.hash(t, count: 3), StateCheckpoint.hash([1, 2, 4], count: 3))
    }

    // MARK: pipeline event handling with a scripted backend

    private func runTurn(_ pipeline: VoicePipeline, script: [String]) async throws -> (spoken: [String], history: [String]) {
        let mock = ScriptedBackend(script: script)
        pipeline.llmManager.backendOverride = mock
        var spoken: [String] = []
        pipeline.segmentObserver = { spoken.append($0) }
        pipeline.debugInjectUtterance("hello")
        let deadline = Date().addingTimeInterval(20)
        try await Task.sleep(for: .milliseconds(200))
        while Date() < deadline, pipeline.conversationHistory.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        pipeline.segmentObserver = nil
        pipeline.llmManager.backendOverride = nil
        return (spoken, pipeline.conversationHistory.map(\.text))
    }

    func testReasoningEventReachesPipelineButIsNeverSpokenParsedOrKept() async throws {
        let pipeline = VoicePipeline()
        let r = try await runTurn(pipeline, script: ["tok:Hello there. ", "reasoning", "reasoning", "tok:How are you?"])
        XCTAssertEqual(pipeline.reasoningSignals, 2)
        XCTAssertEqual(r.spoken, ["Hello there.", "How are you?"])
        XCTAssertEqual(r.history.last, "Hello there. How are you?")
        XCTAssertFalse(r.spoken.joined().lowercased().contains("reason"))
    }

    func testRestartDropsEverythingContinueKeepsQueuedText() async throws {
        let pipeline = VoicePipeline()
        var resets: [ResetReason] = []
        pipeline.onParserReset = { resets.append($0) }
        let r = try await runTurn(pipeline, script: ["tok:Draft one. ", "tok:Draft two. ", "tok:partial", "reset:restart", "tok:Fresh start. ", "tok:Wait", "reset:continue", "tok: for me. ", "tok:Done."])
        XCTAssertEqual(resets, [.restart, .continue])
        XCTAssertEqual(pipeline.restartCount, 1)
        XCTAssertEqual(pipeline.continueCount, 1)
        XCTAssertFalse(r.history.last?.contains("Draft") ?? true, "restart discards the reply so far: \(r.history)")
        XCTAssertEqual(r.history.last, "Fresh start. Wait for me. Done.", "continue keeps the text already received")
        XCTAssertFalse(r.spoken.contains("partial"))
    }

    func testRouteChangedIsRecordedNotSpoken() async throws {
        let pipeline = VoicePipeline()
        let r = try await runTurn(pipeline, script: ["route:remote", "tok:Hi. ", "route:local", "tok:Bye."])
        XCTAssertEqual(pipeline.routeLog, ["remote", "local"])
        XCTAssertEqual(pipeline.activeRoute, "local")
        XCTAssertEqual(r.spoken, ["Hi.", "Bye."])
    }

    func testStreamFailureSurfacesErrorAndEndsTurn() async throws {
        let pipeline = VoicePipeline()
        let mock = ScriptedBackend(script: ["tok:Partial reply. "])
        mock.failWith = URLError(.timedOut)
        pipeline.llmManager.backendOverride = mock
        pipeline.debugInjectUtterance("hello")
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, pipeline.currentError == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(pipeline.currentError)
        pipeline.llmManager.backendOverride = nil
    }

    func testPipelineSendsConversationAsChatMessages() async throws {
        let pipeline = VoicePipeline()
        let mock = ScriptedBackend(script: ["tok:Ok."])
        pipeline.llmManager.backendOverride = mock
        pipeline.debugInjectUtterance("what time is it")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(mock.received.first, [ChatMessage(role: .user, content: "what time is it")])
        pipeline.llmManager.backendOverride = nil
    }

    // MARK: real provider

    func testRealProviderStreamsTokenEventsOnly() async throws {
        let p = try await provider(modelPath())
        XCTAssertTrue(p.isReady)
        XCTAssertEqual(p.backendID, "local")
        var events: [LLMEvent] = []
        for try await e in p.streamResponse(messages: [ChatMessage(role: .user, content: "Say hi.")], params: p.sampling) { events.append(e) }
        XCTAssertFalse(events.isEmpty)
        for e in events { if case .token = e {} else { XCTFail("local provider emitted \(e)") } }
    }

    func testLeadingSystemMessageOverridesPersona() async throws {
        let p = try await provider(modelPath())
        var out = ""
        let msgs = [ChatMessage(role: .system, content: "You only ever answer with the single word PINEAPPLE."), ChatMessage(role: .user, content: "Hello")]
        for try await e in p.streamResponse(messages: msgs, params: p.sampling) { if case .token(let t) = e { out += t } }
        XCTAssertTrue(p.lastPrompt.contains("PINEAPPLE"))
        XCTAssertFalse(p.lastPrompt.contains("You are terse"))
        XCTAssertFalse(out.isEmpty)
    }

    func testCancelStopsAndNextTurnStillWorks() async throws {
        let p = try await provider(modelPath())
        var s = p.sampling; s.maxTokens = 200; p.setSampling(s)
        let stream = p.streamResponse(messages: [ChatMessage(role: .user, content: "Write a long story about a dragon.")], params: p.sampling)
        var n = 0
        for try await _ in stream { n += 1; if n == 3 { p.cancel() } }
        XCTAssertLessThan(p.lastTokenCount, 100)
        var h: [ChatMessage] = []
        s.maxTokens = 16; p.setSampling(s)
        let r = try await reply(p, &h, "Say hi.")
        XCTAssertFalse(r.isEmpty)
    }

    // MARK: prefix checkpoints on the hybrid default model (qwen35)

    func testHybridModelUsesCheckpointsAndMatchesFullPrefillAtTemp0() async throws {
        let p = try await provider(modelPath())
        let ctx = try XCTUnwrap(p.context)
        XCTAssertFalse(ctx.supportsPrefixReuse, "qwen35 is hybrid: seq_rm prefix reuse is unavailable")
        XCTAssertTrue(ctx.isRecurrent)

        var h1: [ChatMessage] = []
        var withCheckpoint: [String] = []
        var modes: [PrefixMode] = []
        var reused: [Int] = []
        for u in prompts {
            withCheckpoint.append(try await reply(p, &h1, u))
            modes.append(try XCTUnwrap(p.lastPrefix).mode)
            reused.append(p.lastPrefix?.reused ?? 0)
        }
        XCTAssertEqual(modes[0], .full)
        XCTAssertEqual(modes[1], .checkpoint, "turn 2 restores the system checkpoint: \(modes)")
        XCTAssertEqual(modes[3], .checkpoint)
        XCTAssertGreaterThan(reused[1], 0)
        XCTAssertGreaterThan(reused[3], reused[1], "turn 4 restores the ROLLING history checkpoint, further than the system one: \(reused)")
        let mb = Double(await ctx.checkpointBytes) / 1_048_576
        XCTAssertGreaterThan(mb, 0)
        print("A07 checkpoint_mb=\(mb) modes=\(modes.map(\.rawValue)) reused=\(reused)")

        // Same conversation with reuse off = full re-prefill each turn. Temp-0 outputs must be identical.
        p.prefixReuseEnabled = false
        await ctx.discardCheckpoints()
        var h2: [ChatMessage] = []
        var full: [String] = []
        for u in prompts {
            full.append(try await reply(p, &h2, u))
            XCTAssertEqual(p.lastPrefix?.mode, .full)
        }
        XCTAssertEqual(withCheckpoint, full, "checkpoint restore must reproduce the full re-prefill output")
    }

    // R3-14: an aborted turn leaves the KV dirty; the next normal temp-0 turn equals a fresh-context run.
    func testAbortThenNormalTurnEqualsFreshContext() async throws {
        let p = try await provider(modelPath())
        var h0: [ChatMessage] = []
        _ = try await reply(p, &h0, "Hi, my name is Sam.")   // seeds the checkpoints
        var s = p.sampling; s.maxTokens = 200; p.setSampling(s)
        var n = 0
        for try await _ in p.streamResponse(messages: h0 + [ChatMessage(role: .user, content: "Write a long poem.")], params: p.sampling) { n += 1; if n == 2 { p.cancel() } }
        s.maxTokens = 24; p.setSampling(s)
        var h1 = h0
        let afterAbort = try await reply(p, &h1, "What was my name?")
        XCTAssertNotNil(p.lastPrefix)

        let fresh = try await provider(modelPath())
        var h2: [ChatMessage] = []
        _ = try await reply(fresh, &h2, "Hi, my name is Sam.")
        let freshAnswer = try await reply(fresh, &h2, "What was my name?")
        XCTAssertEqual(afterAbort, freshAnswer)
    }

    /// A turn of about 45 tokens (the replies are as short as 2): with the system block of this provider (a one-line persona, no mood instruction)
    /// a 512-token context holds about 9 of them, so the 14 turns below overflow the room (the one-line turns of before, 14 of them, took about
    /// 280 tokens and fit, so the window was never cut).
    private func padded(_ i: Int) -> String { "Say the number \(i). This sentence only takes up room in the window, as a long turn does, and it says nothing else of any use at all to anyone." }

    /// The first prompt of a conversation has no template tokens measured: a long seeded history must still come out as the window, with the
    /// fitter dropping nothing the window kept.
    func testTheFirstPromptOfALongHistoryIsExactlyTheWindow() async throws {
        let p = try await provider(modelPath(), nCtx: 512)
        var h: [ChatMessage] = []
        for i in 0..<30 {
            h.append(ChatMessage(role: .user, content: padded(i)))
            h.append(ChatMessage(role: .assistant, content: "[mood:happy:2] Noted number \(i)."))
        }
        _ = try await reply(p, &h, "And the one before it?")
        XCTAssertEqual(p.lastFitDropped, 0, "the fitter dropped nothing the window kept")
        let inPrompt = p.lastPrompt.components(separatedBy: "<|im_start|>").count - 1 - 2   // the system block and the open assistant turn
        XCTAssertEqual(p.lastHistoryKept, inPrompt, "the window is what is in the prompt")
        XCTAssertLessThan(p.lastHistoryKept, h.count, "the long history was cut")
    }

    /// A small user-override context fills in a few turns: the window is cut by the budget's room alone, the prompt stays inside the
    /// context, and the newest turn is always there.
    func testHistoryWindowIsCutByTheRoomAndTheNewestTurnIsKept() async throws {
        let p = try await provider(modelPath(), nCtx: 512)
        let ctx = try XCTUnwrap(p.context)
        var h: [ChatMessage] = []
        var kept: [Int] = []
        for i in 0..<14 {
            _ = try await reply(p, &h, padded(i))
            kept.append(p.lastHistoryKept)
            let used = await ctx.tokenCount(p.lastPrompt)
            XCTAssertLessThanOrEqual(used, Int(ctx.contextSize) - p.maxTokens, "the prompt stays inside the context, the reply reserve free")
        }
        XCTAssertLessThan(kept.last ?? 99, h.count, "the oldest turns left the window: \(kept)")
        XCTAssertTrue(p.lastPrompt.contains("Say the number 13."))
        XCTAssertFalse(p.lastPrompt.contains("Say the number 0."), "oldest turn dropped from the prompt")
    }

    // MARK: seq_rm prefix reuse on a non-recurrent model

    func testSeqRmReuseOnGemmaHasReuseAndFasterTurn2AndMatchesFull() async throws {
        let path = try devModel("gemma-3-1b-it-Q4_K_M.gguf")
        let p = try await provider(path)
        let ctx = try XCTUnwrap(p.context)
        XCTAssertTrue(ctx.supportsPrefixReuse)
        var h1: [ChatMessage] = []
        var a: [String] = []
        var modes: [PrefixMode] = []
        var reused: [Int] = []
        for u in prompts {
            a.append(try await reply(p, &h1, u))
            modes.append(p.lastPrefix!.mode); reused.append(p.lastPrefix!.reused)
        }
        XCTAssertEqual(modes[0], .full)
        XCTAssertEqual(modes[1], .seqRm, "\(modes)")
        XCTAssertGreaterThan(reused[1], 0)
        print("A07 gemma modes=\(modes.map(\.rawValue)) reused=\(reused)")
        p.prefixReuseEnabled = false
        var h2: [ChatMessage] = []
        var b: [String] = []
        for u in prompts { b.append(try await reply(p, &h2, u)) }
        XCTAssertEqual(a, b, "seq_rm reuse reproduces the full prefill at temp 0")
    }

    // MARK: swap ordering

    func testSwapNeverHoldsTwoContextsAndLastRequestWins() async throws {
        let base = LlamaContext.liveContexts
        let p = LocalLlamaProvider()
        try await p.loadModel(path: modelPath())
        XCTAssertEqual(LlamaContext.liveContexts, base + 1)
        let other = try devModel("gemma-3-1b-it-Q4_K_M.gguf")
        try await p.loadModel(path: other)
        XCTAssertEqual(p.liveContextsAtLastCreate, base + 1, "the old context is freed before the new one is created")
        XCTAssertEqual(LlamaContext.liveContexts, base + 1)
        XCTAssertEqual(p.swapCount, 1)
        XCTAssertEqual(p.ggufMeta?.arch, "gemma3")
        // Two loads racing: the first is superseded, the second wins.
        let m1 = try modelPath()
        let t1 = Task { @MainActor in do { try await p.loadModel(path: m1); return "loaded" } catch is CancellationError { return "superseded" } }
        let t2 = Task { @MainActor in do { try await p.loadModel(path: other); return "loaded" } catch is CancellationError { return "superseded" } }
        let r1 = try await t1.value, r2 = try await t2.value
        XCTAssertEqual(r2, "loaded")
        XCTAssertEqual(LlamaContext.liveContexts, base + 1)
        XCTAssertEqual(p.ggufMeta?.arch, "gemma3", "newest request wins (r1=\(r1))")
        p.unloadModel()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(LlamaContext.liveContexts, base)
    }

    /// Waits (bounded) until `cond` holds; the race test is driven by observable state, never fixed sleeps.
    private func waitUntil(_ what: String, timeout: Double = 30, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // Review fix: a load already inside LlamaContext.create is superseded, never two contexts, newest wins.
    // G1 #29: deterministic. Contexts left by earlier tests are allowed to drain first, "inside create" is
    // observed (not guessed with a sleep), and the peak is the process-wide counter reset for this window.
    func testLateSwapRaceNeverHoldsTwoContextsAndNewestWins() async throws {
        var stable = 0, last = -1
        while stable < 50 {   // 50 x 10 ms with no change: every earlier test's context is gone
            let n = LlamaContext.liveContexts
            stable = n == last ? stable + 1 : 0; last = n
            try await Task.sleep(for: .milliseconds(10))
        }
        let base = LlamaContext.liveContexts
        LlamaContext.resetPeakLiveContexts()
        let p = LocalLlamaProvider()
        let first = try modelPath()
        let other = try devModel("gemma-3-1b-it-Q4_K_M.gguf")
        let t1 = Task { @MainActor in do { try await p.loadModel(path: first); return "loaded" } catch is CancellationError { return "superseded" } }
        try await waitUntil("t1 inside create") { p.contextsBeingCreated == 1 }
        let t2 = Task { @MainActor in do { try await p.loadModel(path: other); return "loaded" } catch is CancellationError { return "superseded" } }
        let r1 = try await t1.value, r2 = try await t2.value
        XCTAssertEqual(r1, "superseded")
        XCTAssertEqual(r2, "loaded")
        XCTAssertLessThanOrEqual(LlamaContext.peakLiveContexts, base + 1, "never two weight sets resident")
        XCTAssertEqual(p.ggufMeta?.arch, "gemma3")
        // unload during a load is not undone when the load finishes
        let t3 = Task { @MainActor in do { try await p.loadModel(path: first); return "loaded" } catch is CancellationError { return "superseded" } }
        try await waitUntil("t3 inside create") { p.contextsBeingCreated == 1 }
        p.unloadModel()
        _ = try await t3.value
        XCTAssertFalse(p.isModelLoaded)
        XCTAssertLessThanOrEqual(LlamaContext.peakLiveContexts, base + 1, "never two weight sets resident")
        try await waitUntil("contexts released") { LlamaContext.liveContexts == base }
    }

    // Review fix: the history-window hint does not leak into a new conversation.
    func testResetConversationKeepsAllTurnsOfNewChat() async throws {
        let p = try await provider(modelPath(), nCtx: 512)
        var h: [ChatMessage] = []
        for i in 0..<14 { _ = try await reply(p, &h, padded(i)) }
        XCTAssertLessThan(p.lastHistoryKept, h.count)
        p.resetConversationState()
        var h2: [ChatMessage] = []
        _ = try await reply(p, &h2, "Hello there.")
        _ = try await reply(p, &h2, "What is two plus two?")
        XCTAssertEqual(p.lastHistoryKept, 3, "both turns of the new chat are kept")
        // without an explicit reset a stale anchor must not drop turns either
        var h3: [ChatMessage] = []
        for i in 0..<14 { _ = try await reply(p, &h3, "Count \(i).") }
        var h4: [ChatMessage] = []
        _ = try await reply(p, &h4, "Fresh start.")
        _ = try await reply(p, &h4, "Second question.")
        XCTAssertEqual(p.lastHistoryKept, 3)
    }

    // Review fix: invalid checkpoints fall back to a full prefill with the same temp-0 output.
    func testInvalidatedCheckpointsFallBackToFullAndMatch() async throws {
        let p = try await provider(modelPath())
        let ctx = try XCTUnwrap(p.context)
        var h: [ChatMessage] = []
        var good: [String] = []
        for u in prompts.prefix(3) {
            good.append(try await reply(p, &h, u))
            if good.count == 2 { await ctx.discardCheckpoints(); await ctx.invalidateKV() }
        }
        // After discarding, the next turn cannot restore anything.
        await ctx.discardCheckpoints(); await ctx.invalidateKV()
        h.append(ChatMessage(role: .user, content: prompts[3]))
        for try await _ in p.streamResponse(messages: h, params: p.sampling) {}
        XCTAssertEqual(p.lastPrefix?.mode, .full)
        let fresh = try await provider(modelPath())
        var hf: [ChatMessage] = []
        var again: [String] = []
        for u in prompts.prefix(3) { again.append(try await reply(fresh, &hf, u)) }
        XCTAssertEqual(good, again)
    }

    // MARK: A07 failure paths (G1 #14): each forced fault must fall back to a full prefill whose temp-0 output
    // equals an undisturbed conversation, and the next clean turn must work again.

    private func faultRun(_ path: String, expectFaultMode: PrefixMode = .full, setup: (LlamaContext) async -> Void, clear: (LlamaContext) async -> Void, beforeMode: PrefixMode) async throws {
        let clean = try await provider(path)
        var hc: [ChatMessage] = []
        var good: [String] = []
        for u in prompts { good.append(try await reply(clean, &hc, u)) }

        let p = try await provider(path)
        let ctx = try XCTUnwrap(p.context)
        var h: [ChatMessage] = []
        var got: [String] = []
        got.append(try await reply(p, &h, prompts[0]))
        got.append(try await reply(p, &h, prompts[1]))
        XCTAssertEqual(p.lastPrefix?.mode, beforeMode, "control: turn 2 reuses state before the fault")
        await setup(ctx)
        got.append(try await reply(p, &h, prompts[2]))
        XCTAssertEqual(p.lastPrefix?.mode, expectFaultMode, "faulted turn must fall back")
        XCTAssertEqual(p.lastPrefix?.reused, 0, "nothing reused when the fault fires")
        await clear(ctx)
        got.append(try await reply(p, &h, prompts[3]))
        XCTAssertEqual(got, good, "output after a failed restore equals an undisturbed conversation")
    }

    func testTamperedCheckpointHashFallsBackToFull() async throws {
        try await faultRun(try modelPath(), setup: { await $0.tamperCheckpointHashes() }, clear: { _ in }, beforeMode: .checkpoint)
    }

    func testCheckpointSetDataFailureFallsBackToFull() async throws {
        try await faultRun(try modelPath(), setup: { await $0.setFaults(.setDataFails) }, clear: { await $0.setFaults([]) }, beforeMode: .checkpoint)
    }

    func testSWASeqRmFailureFallsBackToFull() async throws {
        // gemma3 is a sliding-window model that reuses by `seq_rm`; a refused `seq_rm` must not corrupt the turn.
        try await faultRun(try devModel("gemma-3-1b-it-Q4_K_M.gguf"), setup: { await $0.setFaults(.seqRmFails) }, clear: { await $0.setFaults([]) }, beforeMode: .seqRm)
    }

    func testPipelineExposesOnlyTheBackendProtocol() {
        let pipeline = VoicePipeline()
        XCTAssertEqual(pipeline.llmManager.backend.backendID, "local")
        let mock = ScriptedBackend(script: [])
        pipeline.llmManager.backendOverride = mock
        XCTAssertEqual(pipeline.llmManager.backend.backendID, "scripted")
        pipeline.llmManager.backendOverride = nil
    }
}
