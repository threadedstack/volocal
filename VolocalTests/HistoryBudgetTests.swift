import XCTest
@testable import Volocal

/// C03 part 2 (context plan 4.1): the history window is whatever is left of the loaded context, the prompt is cut to it and measured whole,
/// the conversation stays complete in RAM up to the window, and the remote request is cut to the remote window.
// target: sim (pure arithmetic and logic over an injected tokenizer: no model, audio, thermal, lock or performance dependency)
@MainActor
final class HistoryBudgetTests: XCTestCase {
    private static func count(_ s: String) -> Int { (s.utf8.count + 3) / 4 }
    private static func words(_ n: Int, _ tag: String) -> String { (0..<n).map { "\(tag)\($0)" }.joined(separator: " ") }
    private static func exchanges(_ n: Int, words per: Int = 30) -> [ChatMessage] {
        (0..<n).flatMap { i in
            [ChatMessage(role: .user, content: "q\(i) " + words(per, "u\(i)_")), ChatMessage(role: .assistant, content: "[mood:happy:2] a\(i) " + words(per, "a\(i)_"))]
        }
    }

    // MARK: Assembly: the room, the whole-prompt measure, the fewest oldest exchanges

    private func assemble(_ conversation: [ChatMessage], room: Int, limit: Int, fitCount: @escaping (String) -> Int = HistoryBudgetTests.count,
                          tokens: (String) -> Int = HistoryBudgetTests.count) async -> LocalLlamaProvider.Assembled {
        let composed = PromptComposer.compose()
        let counts = conversation.map { Self.count($0.content) }
        return await LocalLlamaProvider.assemble(
            conversation: conversation, counts: counts, hint: 0, room: room, persona: composed.persona, protectedSuffix: composed.suffix,
            renderTools: [], tooling: nil, template: ChatTemplates.qwen3, thinking: .off, onWindow: { _, _ in }, reserve: { 20 }, imageTokens: { _ in 0 },
            fit: { input, reserve in PromptFitter.fit(input, budget: max(8, limit + 20 - reserve), count: fitCount) },
            limit: limit, promptTokens: { tokens($0) })
    }

    func testTheWindowHoldsEverythingTheRoomAllowsAndNothingElse() async {
        let conversation = Self.exchanges(60) + [ChatMessage(role: .user, content: "newest")]
        let big = await assemble(conversation, room: 1_000_000, limit: 1_000_000)
        XCTAssertEqual(big.windowStart, 0, "no turn count or token count limits the window")
        XCTAssertEqual(big.chat.count, conversation.count)
        let counts = conversation.map { Self.count($0.content) }
        let room = counts.reduce(0, +) / 2
        let half = await assemble(conversation, room: room, limit: 1_000_000)
        XCTAssertLessThanOrEqual(counts[half.windowStart...].reduce(0, +), room, "history used is at most the room")
        XCTAssertGreaterThan(counts[(half.windowStart - 2)...].reduce(0, +), room, "and one more exchange would not fit: only the room cut it")
    }

    func testThePromptIsMeasuredWholeAndRefittedWhenItsPartsUndercount() async {
        // The fitter's counter reads a fifth of what the whole prompt costs: without the whole-prompt measure the prompt would overflow.
        let conversation = Self.exchanges(40) + [ChatMessage(role: .user, content: "newest")]
        let limit = 700
        let built = await assemble(conversation, room: 1_000_000, limit: limit, fitCount: { Self.count($0) / 5 })
        XCTAssertLessThanOrEqual(Self.count(built.prompt), limit, "the prompt stays inside the context less the reply reserve")
        XCTAssertEqual(built.tokens, Self.count(built.prompt))
        XCTAssertEqual(built.rendered.last?.content, "newest", "the newest turn is kept")
    }

    /// The remote fit keeps as much as fits: with the framing per message counted, the request is inside the limit and the next older exchange would not fit.
    func testTheRemoteFitKeepsAsMuchAsFits() {
        for (perMessage, limit) in [(8, 800), (20, 1_500), (3, 640), (40, 3_000)] {
            let history = Self.exchanges(60) + [ChatMessage(role: .user, content: "newest")]
            var input = ChatTemplates.qwen3.fitInput(persona: "persona", protectedSuffix: "", history: history, thinking: .off, imageTokens: { _ in 0 }, tooling: nil)
            input.systemHead = ""; input.systemTail = ""; input.generationPrefix = ""
            for i in input.turns.indices { input.turns[i].head = ""; input.turns[i].tail = "" }
            let fit = LLMManager.fitWhole(input, limit: limit, perMessage: Double(perMessage), framed: 1, count: { Self.count($0) })
            let whole = fit.tokens + perMessage * (fit.turns.count + 1)
            XCTAssertLessThanOrEqual(whole, limit, "inside the limit (per message \(perMessage))")
            // The next older exchange, with its framing, would not fit.
            let first = try! XCTUnwrap(fit.turns.first).source
            XCTAssertGreaterThanOrEqual(first, 2)
            let exchange = Self.count(history[first - 2].content) + Self.count(history[first - 1].content) + 2 * perMessage
            XCTAssertGreaterThan(whole + exchange, limit, "the exchange the cut left out would not fit: \(whole) + \(exchange) vs \(limit)")
            XCTAssertEqual(fit.turns.last.map { history[$0.source].content }, "newest", "the newest turn is kept")
        }
    }

    /// The framing is rounded once over the whole request, not per message: 5.4 tokens over 80 messages reserve 432, not 480, and the per-message shares add up to the same.
    func testFramingIsRoundedOnceOverTheWholeRequest() {
        XCTAssertEqual(RemoteHistoryCut.framing(5.4, messages: 80), 432)
        XCTAssertEqual(RemoteHistoryCut.framing(5, messages: 80), 400, "a whole framing gives what it gave before")
        XCTAssertEqual(RemoteHistoryCut.framing(0.4, messages: 80), 32)
        for pm in [5.4, 0.4, 5.0, 3.75] {
            for m in [1, 7, 80] {
                let shares = (0..<m).reduce(0) { $0 + RemoteHistoryCut.framing(pm, messageFromNewest: $1) }
                XCTAssertEqual(shares, RemoteHistoryCut.framing(pm, messages: m), "pm \(pm) over \(m)")
            }
        }
    }

    /// With a fractional framing the cut keeps the exchange that fits under the exact count and the old per-message ceiling would have dropped.
    func testAFractionalFramingKeepsTheExchangeThatFits() {
        let history = Self.exchanges(60) + [ChatMessage(role: .user, content: "newest")]
        var input = ChatTemplates.qwen3.fitInput(persona: "persona", protectedSuffix: "", history: history, thinking: .off, imageTokens: { _ in 0 }, tooling: nil)
        input.systemHead = ""; input.systemTail = ""; input.generationPrefix = ""
        for i in input.turns.indices { input.turns[i].head = ""; input.turns[i].tail = "" }
        let pm = 5.4
        let limit = 1_500
        let exact = LLMManager.fitWhole(input, limit: limit, perMessage: pm, framed: 1, count: { Self.count($0) })
        let ceiled = LLMManager.fitWhole(input, limit: limit, perMessage: 6, framed: 1, count: { Self.count($0) })
        XCTAssertGreaterThanOrEqual(exact.turns.count, ceiled.turns.count, "never keeps less than the per-message ceiling did")
        let used = exact.tokens + RemoteHistoryCut.framing(pm, messages: exact.turns.count + 1)
        XCTAssertLessThanOrEqual(used, limit, "inside the limit")
        let first = try! XCTUnwrap(exact.turns.first).source
        let exchange = Self.count(history[first - 2].content) + Self.count(history[first - 1].content) + RemoteHistoryCut.framing(pm, messages: exact.turns.count + 3) - RemoteHistoryCut.framing(pm, messages: exact.turns.count + 1)
        XCTAssertGreaterThan(used + exchange, limit, "the next exchange would not fit")
    }

    /// c03-remote on the phone (app log `[llm.remote] window start=100 kept=79 of=179 room=2825 memory=573 n=4096`, evidence docs/ai/evidence/C03/r2-03-*): window 4096,
    /// reply 48, system 210, tools 423, memory block 573, so with the request's fixed tokens (7) the room is 4096-210-423-48-7-573 = 2835. The 79 kept messages hold
    /// 2344 text tokens, the exchange before them 60; the server counted 3957 for the request (783 system, 423 tools, 2344 text, 407 framing: 5 per message and 7
    /// fixed). The two requests before it (14 messages: 1076 reported, 999 counted; 16: 1115, 1028) give exactly that. With the exchange kept the request is
    /// 4022, inside 4048. Reset chat cleared those and the cut fell back on a whole 6 per message (the only whole number between the 5.2 the exchange needed and
    /// the 6.1 the window needed): 81 messages reserved 486 against 405 used, and the exchange that fit was dropped.
    func testTheFramingTheServerReportedSurvivesAResetAndKeepsTheExchangeThatFits() {
        let cut = RemoteHistoryCut()
        cut.lastCounted = (tokens: 999, messages: 14); cut.absorb(usage: 1076)
        cut.lastCounted = (tokens: 1028, messages: 16); cut.absorb(usage: 1115)
        cut.start = 40; cut.anchor = "user|x"
        cut.reset()
        XCTAssertEqual(cut.start, 0); XCTAssertNil(cut.anchor)
        let cal = try! XCTUnwrap(RemoteHistoryCut.framing(samples: cut.samples), "the calibration survives a new conversation")
        XCTAssertEqual(cal.perMessage, 5.0, accuracy: 1e-9); XCTAssertEqual(cal.fixed, 7)
        let room = 4096 - 210 - 0 - 423 - 48 - cal.fixed - 573
        XCTAssertEqual(room, 2835)
        func keptMessages(_ pm: Double) -> Int {
            let counts = [30, 30] + (0..<79).map { $0 < 70 ? 30 : 29 }   // the exchange before (60) and 79 messages (70 x 30 + 9 x 29 = 2361: the last 17 less, below)
            var c = counts; c[c.count - 1] -= 17                         // 2344 text tokens in all
            let roles: [ChatMessage.Role] = [.user, .assistant] + (0..<79).map { $0 % 2 == 0 ? .user : .assistant }
            let sized = c.enumerated().map { i, t in t + RemoteHistoryCut.framing(pm, messageFromNewest: c.count - 1 - i) }
            return c.count - HistoryWindow.start(roles: roles, tokens: sized, room: room)
        }
        XCTAssertEqual(keptMessages(cal.perMessage), 81, "calibrated by the server's two reports the exchange that fits is kept")
        XCTAssertEqual(keptMessages(6), 79, "with a whole 6 per message (the fallback after a reset) it was dropped")
    }

    /// The calibration describes one server's template: another base URL or model name clears it.
    func testAnotherEndpointClearsTheFramingSamples() {
        let cut = RemoteHistoryCut()
        cut.adopt(endpoint: "http://a|m1")
        cut.lastCounted = (tokens: 999, messages: 14); cut.absorb(usage: 1076)
        cut.adopt(endpoint: "http://a|m1")
        XCTAssertEqual(cut.samples.count, 1, "the same endpoint keeps it")
        cut.lastCounted = (tokens: 1028, messages: 16)
        cut.adopt(endpoint: "http://a|m2")
        XCTAssertTrue(cut.samples.isEmpty, "another model: no stale sample mixes into a new fit")
        XCTAssertNil(cut.lastCounted)
        cut.lastCounted = (tokens: 1028, messages: 16); cut.absorb(usage: 1115)
        cut.adopt(endpoint: "http://b|m2")
        XCTAssertTrue(cut.samples.isEmpty, "another base URL")
    }

    func testBoundedReadDropsTheFewestOldestWholeExchanges() async {
        let conversation = Self.exchanges(30) + [ChatMessage(role: .user, content: "newest")]
        let limit = 900
        let built = await assemble(conversation, room: 1_000_000, limit: limit)
        XCTAssertLessThanOrEqual(built.tokens, limit)
        XCTAssertGreaterThan(built.fit.droppedTurns, 0)
        XCTAssertEqual(built.fit.droppedTurns % 2, 0, "whole exchanges")
        XCTAssertEqual(built.rendered[1].role, .user, "the prompt starts on a user turn")
        // The fewest: room for one more exchange keeps one more.
        let exchange = Self.count(conversation[0].content) + Self.count(conversation[1].content) + 16
        let more = await assemble(conversation, room: 1_000_000, limit: limit + exchange)
        XCTAssertEqual(more.fit.droppedTurns, built.fit.droppedTurns - 2)
    }

    func testTheReserveIsTheMeasuredToolBlockNotAFixedAllowance() async {
        // The fitter's budget is the context less exactly what the reserve closure returns: nothing is added on top.
        var seen: [Int] = []
        let composed = PromptComposer.compose()
        let tools = [LookTool().spec.forLocal]
        // The measured block: the whole tool section the template adds to a prompt, counted.
        let messages = [ChatMessage(role: .system, content: "s"), ChatMessage(role: .user, content: "")]
        let reserved = Self.count(ChatTemplates.qwen3.render(messages, addGenerationPrompt: true, thinking: .off, tooling: ToolPrompt(format: HermesToolFormat(), tools: tools)))
            - Self.count(ChatTemplates.qwen3.render(messages, addGenerationPrompt: true, thinking: .off, tooling: nil))
        XCTAssertGreaterThan(reserved, 0, "the tools add a measured block")
        let conversation = Self.exchanges(3) + [ChatMessage(role: .user, content: "newest")]
        _ = await LocalLlamaProvider.assemble(
            conversation: conversation, counts: conversation.map { Self.count($0.content) }, hint: 0, room: 100_000, persona: composed.persona,
            protectedSuffix: composed.suffix, renderTools: tools, tooling: ToolPrompt(format: HermesToolFormat(), tools: tools), template: ChatTemplates.qwen3, thinking: .off, onWindow: { _, _ in },
            reserve: { reserved }, imageTokens: { _ in 0 }, fit: { input, reserve in seen.append(reserve); return PromptFitter.fit(input, budget: 100_000, count: Self.count) },
            limit: 100_000, promptTokens: { Self.count($0) })
        XCTAssertEqual(seen, [reserved], "the fitter is given the measured block, not a fixed allowance on top")
    }

    // MARK: RAM: complete up to the window, nothing before it

    func testSeveralHundredEntriesStayCompleteInRAM() {
        let pipeline = VoicePipeline()
        pipeline.conversationHistory = (0..<600).map { ConversationMessage(role: $0 % 2 == 0 ? .user : .assistant, text: "m\($0)") }
        pipeline.dropOutsideWindow()
        XCTAssertEqual(pipeline.conversationHistory.count, 600, "no entry cap: with no window recorded nothing leaves RAM")
    }

    func testOnlyWhatIsInFrontOfTheWindowLeavesRAM() {
        let pipeline = VoicePipeline()
        pipeline.conversationHistory = (0..<600).map { ConversationMessage(role: $0 % 2 == 0 ? .user : .assistant, text: "m\($0)") }
        let start = pipeline.conversationHistory[400].id
        _ = pipeline.llmManager.remote
        pipeline.llmManager.remoteCut.retainedID = start
        pipeline.dropOutsideWindow()
        XCTAssertEqual(pipeline.conversationHistory.count, 200)
        XCTAssertEqual(pipeline.conversationHistory.first?.id, start)
        XCTAssertEqual(pipeline.conversationHistory.first?.role, .user, "it still starts on a user turn")
    }

    // MARK: The remote request is cut to its window

    private func remoteSetup(n: Int) -> LLMManager {
        let m = LLMManager()
        m.local.contextParams.nCtx = n
        return m
    }

    func testTheRemoteRequestIsCutToTheWindowAndKeepsItsBytesFromTurnToTurn() async {
        let m = remoteSetup(n: 2_000)
        let system = ChatMessage(role: .system, content: "sys")
        let conversation = Self.exchanges(40, words: 12) + [ChatMessage(role: .user, content: "newest")]
        let sent = await m.cutForRemote([system] + conversation)
        XCTAssertEqual(sent.first?.role, .system)
        XCTAssertEqual(sent.last?.content, "newest")
        XCTAssertLessThan(sent.count, conversation.count + 1, "the conversation is cut to the window")
        XCTAssertEqual(sent[1].role, .user, "on a whole exchange")
        let start = m.remoteCut.start
        XCTAssertGreaterThan(start, 0)
        // One more exchange, and room for it: the cut does not move, so the bytes in front of the new turn are the same.
        m.local.contextParams.nCtx = 3_000
        let next = conversation.dropLast() + [ChatMessage(role: .assistant, content: "reply"), ChatMessage(role: .user, content: "newest 2")]
        let again = await m.cutForRemote([system] + next)
        XCTAssertEqual(m.remoteCut.start, start)
        XCTAssertEqual(Array(again.prefix(sent.count)).map(\.content).dropLast(), Array(sent).map(\.content).dropLast())
    }

    func testTheNewestMessageCarryingARecallBlockIsSentWholeAndItsTokensTakeRoom() async {
        let history = Self.exchanges(40, words: 12)
        let lines = (0..<12).map { "2026-12-02, the user said: fact number \($0) about their garden and the dog." }.joined(separator: "\n")
        let block = "[Facts you remember about the user from earlier conversations, use them if they help]\n" + lines + "\n[End of memory]\n" + RecallBlock.instruction
        let plain = ChatMessage(role: .user, content: "What is my dog called?")
        let withBlock = ChatMessage(role: .user, content: RecallBlock.prompt(recall: block, text: "What is my dog called?"))
        let system = ChatMessage(role: .system, content: "sys")
        let a = remoteSetup(n: 2_000)
        let without = await a.cutForRemote([system] + history + [plain])
        let b = remoteSetup(n: 2_000)
        let with = await b.cutForRemote([system] + history + [withBlock])
        XCTAssertEqual(with.last?.content, withBlock.content, "the block, its answer line and the question are sent exactly")
        XCTAssertEqual(without.last?.content, plain.content)
        XCTAssertLessThan(with.count, without.count, "the block's tokens take room: an older exchange that fits without it is cut with it")
        XCTAssertEqual(with[1].role, .user, "still on a whole exchange")
    }

    func testARemoteWindowThatHoldsEverythingSendsEverything() async {
        let m = remoteSetup(n: 1_000_000)
        let conversation = Self.exchanges(40, words: 12) + [ChatMessage(role: .user, content: "newest")]
        let sent = await m.cutForRemote(conversation)
        XCTAssertEqual(sent.count, conversation.count)
    }

    // MARK: No hard-coded limit remains

    func testTheRemovedNamesAreGoneFromTheSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Volocal")
        let names = ["maxHistoryEntries", "trimEntries", "trimHistory", "slackTurns", "fitSlackTokens", "HistoryWindow.Config", "historyWindow", "maxTurns", "restoreWindow(limit"]
        var found: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for n in names where text.contains(n) { found.append("\(url.lastPathComponent): \(n)") }
        }
        XCTAssertEqual(found, [])
        // The numbers at their former sites: the fixed 600-token and 6-turn caps, the 80-entry cap and restore limit, the fitter's tool
        // allowance of 160 and its slack of 8.
        func source(_ path: String) throws -> String { try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
        let former: [(String, [String])] = [
            ("LLM/LLMBackend.swift", ["= 600", "= 6", "= 2\n"]),
            ("Pipeline/VoicePipeline.swift", ["= 80", "limit: 80"]),
            ("LLM/LocalLlamaProvider.swift", ["+ 160", "joined(separator: \"\\n\")) + 160"]),
            ("LLM/LlamaContext.swift", ["= 8\n", "- 8)"]),
            ("Memory/TimelineRecorder.swift", ["limit * 4", "limit: 80"]),
        ]
        for (path, numbers) in former {
            let text = try source(path)
            for n in numbers { XCTAssertFalse(text.contains(n), "\(path) still has \(n)") }
        }
    }
}
