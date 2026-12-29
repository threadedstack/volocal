import XCTest
@testable import Volocal

/// Scripted pass of a mock backend: tokens, or one step of tool calls (the stream then finishes).
private enum Item { case tok(String), calls([ToolCall]) }

@MainActor
private final class MockToolBackend: LLMBackend {
    var passes: [[Item]]
    private(set) var received: [[ChatMessage]] = []
    private(set) var toolsOffered: [[String]] = []
    nonisolated var backendID: String { "mock-tools" }
    var isReady: Bool { true }
    private(set) var cancels = 0
    var lastToolCallText: String?
    init(passes: [[Item]]) { self.passes = passes }
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        received.append(messages); toolsOffered.append(tools.map(\.name))
        let pass = passes.isEmpty ? [] : passes.removeFirst()
        return AsyncThrowingStream { c in
            for item in pass {
                switch item {
                case .tok(let t): c.yield(.token(t))
                case .calls(let calls): c.yield(.toolCalls(calls))
                }
            }
            c.finish()
        }
    }
    func cancel() { cancels += 1 }
}

private final class TestTool: Tool {
    let name: String
    let description = "test"
    let delay: TimeInterval
    let timeout: TimeInterval?
    let concurrencyGroup: String?
    let requiresConfirmation: Bool
    let needsNetwork: Bool
    let final: Bool
    let maxResultChars: Int
    let text: String
    @MainActor var on = true
    @MainActor var enabled: Bool { on }
    init(_ name: String, delay: TimeInterval = 0, timeout: TimeInterval? = nil, group: String? = nil, confirm: Bool = false,
         network: Bool = false, final: Bool = false, maxChars: Int = 1500, text: String = "ok") {
        self.name = name; self.delay = delay; self.timeout = timeout; self.concurrencyGroup = group; self.requiresConfirmation = confirm
        self.needsNetwork = network; self.final = final; self.maxResultChars = maxChars; self.text = text
    }
    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        try? await Task.sleep(for: .seconds(delay))
        return ToolResult(callID: call.id, name: name, kind: .ok, text: text, final: final)
    }
}

/// A tool that never looks at cancellation or time (the loop must still end its call).
private final class DeafTool: Tool {
    let name = "deaf"; let description = "test"; let timeout: TimeInterval? = 0.3
    var concurrencyGroup: String? { group }
    let group: String?
    init(group: String? = nil) { self.group = group }
    @MainActor var enabled: Bool { true }
    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }   // never returns
        return ToolResult(callID: call.id, name: name, kind: .ok)
    }
}

private extension VisionImage {
    static func testImage() -> VisionImage { VisionImage(width: 2, height: 2, rgb: Data((0..<12).map { _ in UInt8.random(in: 0...255) })) }
}

// target: sim (pure logic, history and a mock backend: no model, audio, sensor, thermal, lock or performance dependency)
@MainActor
final class ToolLoopTests: XCTestCase {
    private func loop(_ tools: [any Tool]) -> ToolLoop {
        let r = ToolRegistry()
        tools.forEach { r.register($0) }
        return ToolLoop(registry: r)
    }
    private func call(_ n: String, _ args: [ToolArg] = []) -> ToolCall { ToolCall(name: n, args: args) }
    private func elapsed(_ body: () async -> Void) async -> TimeInterval { let t = Date(); await body(); return Date().timeIntervalSince(t) }

    // MARK: Loop

    func testParallelCallsRunTogetherAndReturnInCallOrder() async {
        let l = loop([TestTool("par_a", delay: 1, text: "A"), TestTool("par_b", delay: 1, text: "B")])
        let calls = [call("par_b"), call("par_a")]
        var results: [ToolResult] = []
        let t = await elapsed { results = await l.run(calls, context: ToolContext()) }
        XCTAssertLessThan(t, 1.8, "two 1 s calls of one step must overlap")
        XCTAssertGreaterThanOrEqual(t, 0.95)
        XCTAssertEqual(results.map(\.text), ["B", "A"])
        XCTAssertEqual(results.map(\.callID), calls.map(\.id))
        XCTAssertEqual(results.map(\.name), ["par_b", "par_a"])
    }

    func testConcurrencyGroupSerializesItsCallsOnly() async {
        let l = loop([TestTool("g1", delay: 0.4, group: "cam"), TestTool("g2", delay: 0.4, group: "cam"), TestTool("free", delay: 0.4)])
        var results: [ToolResult] = []
        let t = await elapsed { results = await l.run([call("g1"), call("g2"), call("free")], context: ToolContext()) }
        XCTAssertGreaterThanOrEqual(t, 0.78, "same group: one after the other")
        XCTAssertLessThan(t, 1.15, "the ungrouped call overlaps the group")
        XCTAssertEqual(results.map(\.name), ["g1", "g2", "free"])
        XCTAssertEqual(ToolLoop.units(["a", nil, "a", "b", "b"]), [[0, 2], [1], [3, 4]])
    }

    func testRoundsCapAndAllFinalEnds() {
        func res(_ final: Bool) -> ToolResult { ToolResult(callID: "c", name: "t", kind: .ok, final: final) }
        var r = ToolLoop.Rounds()
        XCTAssertTrue(r.offersTools)
        r.record([res(false)]); r.record([res(false), res(true)])
        XCTAssertTrue(r.offersTools, "a non-final result keeps the rounds going")
        r.record([res(false)])
        XCTAssertEqual(r.count, 3)
        XCTAssertFalse(r.offersTools, "maxToolRounds reached")
        var f = ToolLoop.Rounds()
        f.record([res(true), res(true)])
        XCTAssertFalse(f.offersTools, "every result final: the reply follows")
        XCTAssertEqual(ToolLoop.maxRounds, 3)
    }

    func testTimeoutEvenWhenTheToolIgnoresCancellation() async {
        let l = loop([TestTool("slow", delay: 30, timeout: 0.3), DeafTool()])
        var results: [ToolResult] = []
        let t = await elapsed { results = await l.run([call("slow"), call("deaf")], context: ToolContext()) }
        XCTAssertEqual(results.map(\.kind), [.timeout, .timeout])
        XCTAssertLessThan(t, 1.5)
    }

    func testAToolWithoutADeclaredLimitHasNoLimitInForceAndIsStillCancellable() async {
        XCTAssertNil(TestTool("any").timeout)
        XCTAssertNil(LookTool().timeout, "look declares no limit")
        XCTAssertNil(ToolLimits.shared.limit(for: TestTool("any")), "no declared limit: none in force")
        let l = loop([TestTool("long", delay: 1.2, text: "done")])   // longer than the old 10 s default would matter only if one existed
        let r = await l.run([call("long")], context: ToolContext())
        XCTAssertEqual(r.map(\.kind), [.ok])
        // still cancellable at any moment
        let l2 = loop([TestTool("forever", delay: 600)])
        let task = Task { await l2.run([call("forever")], context: ToolContext()) }
        try? await Task.sleep(for: .milliseconds(150))
        l2.cancel()
        let c = await task.value
        XCTAssertEqual(c.map(\.kind), [.cancelled])
    }

    func testADeclaredLimitIsUserConfigurablePersistedAndResettable() async {
        let defaults = UserDefaults(suiteName: "ToolLimitsTests-\(UUID().uuidString)")!
        let limits = ToolLimits(defaults: defaults)
        let t = TestTool("lim", delay: 30, timeout: 20)
        limits.declare("lim", 20)
        XCTAssertEqual(limits.limit(for: t), 20)
        limits.set("lim", seconds: 3)
        XCTAssertEqual(limits.limit(for: t), 3)
        XCTAssertEqual(ToolLimits(defaults: defaults).overrides["lim"], 3, "persisted")
        limits.set("lim", seconds: 0)
        limits.set("lim", seconds: -4)
        XCTAssertEqual(limits.seconds(for: "lim"), 3, "only a value above zero is a limit")
        limits.set("lim", seconds: 1800)
        XCTAssertEqual(limits.seconds(for: "lim"), 1800, "no upper bound")
        limits.reset("lim")
        XCTAssertEqual(limits.limit(for: t), 20, "back to the tool's own value")
        limits.set("unknown", seconds: 5)
        XCTAssertNil(limits.seconds(for: "unknown"), "only a tool that declares a limit has one")
        // the loop uses the user's value
        ToolLimits.shared.declare("userlim", 30)
        ToolLimits.shared.set("userlim", seconds: 1)
        defer { ToolLimits.shared.reset("userlim"); ToolLimits.shared.declare("userlim", nil) }
        let l = loop([TestTool("userlim", delay: 30, timeout: 30)])
        var r: [ToolResult] = []
        let el = await elapsed { r = await l.run([call("userlim")], context: ToolContext()) }
        XCTAssertEqual(r.map(\.kind), [.timeout])
        XCTAssertLessThan(el, 4)
    }

    func testBargeInCancelsRunningCalls() async {
        let l = loop([TestTool("slow", delay: 30), TestTool("slow2", delay: 30)])
        let task = Task { await l.run([call("slow"), call("slow2")], context: ToolContext()) }
        try? await Task.sleep(for: .milliseconds(200))
        let t = Date()
        l.cancel()
        let results = await task.value
        XCTAssertEqual(results.map(\.kind), [.cancelled, .cancelled])
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.5)
    }

    func testRefusals() async {
        let l = loop([TestTool("danger", confirm: true), TestTool("web", network: true), TestTool("off")])
        (l.registry.tool(named: "off") as? TestTool)?.on = false
        let offline = ToolContext(networkAllowed: { false })
        var r = await l.run([call("danger"), call("web"), call("off"), call("nope")], context: offline)
        XCTAssertEqual(r.map(\.kind), [.refused, .refused, .refused, .refused])
        XCTAssertEqual(r[0].text, "needs confirmation")
        XCTAssertEqual(r[1].text, "the network is not available")
        r = await l.run([call("web")], context: ToolContext(networkAllowed: { true }))
        XCTAssertEqual(r.first?.kind, .ok, "online: the network tool runs")
    }

    func testInvalidArgumentsAreAnsweredWithoutRunningTheTool() async {
        let l = loop([TestTool("t", delay: 0.5)])
        var bad = call("t"); bad.invalidArguments = "{not json"
        let started = Date()
        let r = await l.run([bad], context: ToolContext())
        XCTAssertEqual(r[0].kind, .error)
        XCTAssertEqual(r[0].text, "invalid arguments: {not json")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3, "the tool was not run")
    }

    func testResultsAreTrimmedToTheToolBudget() async {
        let l = loop([TestTool("big", maxChars: 50, text: String(repeating: "x", count: 500))])
        let r = await l.run([call("big")], context: ToolContext())
        XCTAssertEqual(r[0].text, String(repeating: "x", count: 50) + "... (truncated)")
    }

    // MARK: History

    private func step(_ id: String, images: [VisionImage] = []) -> (calls: [ToolCall], results: [ToolResult]) {
        let c = ToolCall(id: id, name: "look")
        return ([c], [ToolResult(callID: id, name: "look", kind: .ok, text: "ok", images: images, final: true)])
    }

    func testToolStepsAreStoredAsEntriesAndRenderedBackNextTurn() {
        var h: [ConversationMessage] = []
        h.appendUserMessage("what is this")
        let s = step("c1")
        h.appendToolStep(text: "", rawText: "<tool_call>look</tool_call>", calls: s.calls, results: s.results)
        h.append(ConversationMessage(role: .assistant, text: "A circle.", rawText: "[mood:calm:2]A circle."))
        h.appendUserMessage("and the colour?")
        XCTAssertEqual(h.map(\.role), [.user, .assistant, .tool, .assistant, .user])
        XCTAssertEqual(h[1].toolCalls.map(\.name), ["look"])
        XCTAssertEqual(h[2].toolResult?.callID, "c1")
        XCTAssertEqual(h[2].text, "look -> ok: ok")
        let chat = h.chatMessages
        XCTAssertEqual(chat.map(\.role), [.user, .assistant, .tool, .assistant, .user])
        XCTAssertEqual(chat[1].content, "<tool_call>look</tool_call>", "the generated call text is kept verbatim")
        XCTAssertEqual(chat[1].toolCalls.first?.id, "c1")
        XCTAssertEqual(chat[2].toolCallID, "c1")
        XCTAssertEqual(h.transcriptEntries.map(\.role), [.user, .tool, .assistant, .user], "an empty tool-step bubble is not shown")
    }

    func testHistoryWindowKeepsWholeTurnsWithTheirToolSteps() {
        let roles: [ChatMessage.Role] = [.user, .assistant, .tool, .assistant, .user, .assistant, .tool, .assistant, .user]
        let tokens = [10, 5, 5, 10, 10, 5, 5, 10, 10]
        let s = HistoryWindow.start(roles: roles, tokens: tokens, room: 40)
        XCTAssertEqual(s, 4, "starts at a user entry: the first turn's call and result go together")
        let t = HistoryWindow.start(roles: roles, tokens: tokens, room: 30)
        XCTAssertEqual(roles[t], .user)
    }

    private func turn(_ role: String, _ body: String, group: Int, step: Int? = nil, source: Int = 0, images: Int = 0) -> PromptFitter.Turn {
        .init(head: "<\(role)> ", body: body, tail: " <end>\n", imageTokens: images, group: group, step: step, source: source)
    }
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }

    func testPromptFitterDropsWholeGroupsNeverResultsWithoutTheirCall() {
        let turns = [turn("user", "one", group: 1), turn("asst", "call", group: 1, step: 1), turn("tool", "result", group: 1, step: 1), turn("asst", "reply", group: 1),
                     turn("user", "two", group: 2)]
        let inp = PromptFitter.Input(systemHead: "<sys> ", persona: "p", protectedSuffix: "", systemTail: " <end>\n", turns: turns, generationPrefix: "<a> ")
        let total = PromptFitter.fit(inp, budget: 1000, count: words).tokens
        let out = PromptFitter.fit(inp, budget: total - 1, count: words)
        XCTAssertEqual(out.turns.map(\.group), [2], "the oldest group goes whole: no tool result stays without its user turn and call")
        XCTAssertEqual(out.droppedTurns, 4)
    }

    func testPromptFitterDropsAnOldToolStepWholeInsideTheNewestGroup() {
        let turns = [turn("user", "q", group: 1),
                     turn("asst", "call1 \(String(repeating: "w ", count: 30))", group: 1, step: 1), turn("tool", "r1 \(String(repeating: "w ", count: 30))", group: 1, step: 1),
                     turn("asst", "call2", group: 1, step: 2), turn("tool", "r2", group: 1, step: 2)]
        let inp = PromptFitter.Input(systemHead: "<sys> ", persona: "p", protectedSuffix: "", systemTail: " <end>\n", turns: turns, generationPrefix: "<a> ")
        let out = PromptFitter.fit(inp, budget: 40, count: words)
        XCTAssertEqual(out.turns.map(\.step), [nil, 2, 2], "step 1 (call and result) is gone together, the user entry and the latest step stay")
    }

    func testFitInputGroupsAndKeepsSourceIndexes() {
        let msgs: [ChatMessage] = [ChatMessage(role: .user, content: "q1"), ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "a", name: "look")]),
                                   ChatMessage(role: .tool, content: "r", toolCallID: "a"), ChatMessage(role: .assistant, content: "done"), ChatMessage(role: .user, content: "q2")]
        let inp = ChatTemplates.chatml.fitInput(persona: "p", protectedSuffix: "", history: msgs, thinking: .off)
        XCTAssertEqual(inp.turns.map(\.group), [1, 1, 1, 1, 2])
        XCTAssertEqual(inp.turns.map(\.step), [nil, 1, 1, nil, nil])
        XCTAssertEqual(inp.turns.map(\.source), [0, 1, 2, 3, 4])
    }

    func testOlderImagesCollapseAndTheLookImageSurvivesTheWindow() throws {
        let old = VisionImage.testImage(), new = VisionImage.testImage()
        var h: [ConversationMessage] = []
        h.appendUserMessage("first")
        let s1 = step("c1", images: [old]); h.appendToolStep(text: "", rawText: nil, calls: s1.calls, results: s1.results)
        h.append(ConversationMessage(role: .assistant, text: "ok"))
        h.appendUserMessage("again")
        let s2 = step("c2", images: [new]); h.appendToolStep(text: "", rawText: nil, calls: s2.calls, results: s2.results)
        h.releaseOlderImagePixels()
        XCTAssertFalse(try XCTUnwrap(h[2].toolResult).images[0].hasPixels, "older look picture released")
        XCTAssertTrue(try XCTUnwrap(h[6].toolResult).images[0].hasPixels, "the newest keeps its pixels")
        let collapsed = ImageHistory.collapseOlder(h.chatMessages)
        XCTAssertTrue(collapsed[2].images.isEmpty)
        XCTAssertEqual(collapsed[2].content, "(camera image) ok")
        XCTAssertEqual(collapsed[6].images.count, 1)
        let start = HistoryWindow.start(roles: collapsed.map(\.role), tokens: Array(repeating: 100, count: collapsed.count),
                                        room: 50, protectFrom: ImageHistory.newestImageIndex(collapsed))
        XCTAssertEqual(start, 4, "the window never starts after the user turn holding the look image")
    }

    // MARK: Pipeline

    private func pipeline(_ backend: MockToolBackend, tools: [any Tool] = [], speaker: FakeSpeaker) -> VoicePipeline {
        let p = VoicePipeline()
        p.speechOverride = speaker
        p.lookAvailable = { false }   // explicit: never depends on camera settings or other suites
        tools.forEach { p.toolRegistry.register($0) }
        p.llmManager.backendOverride = backend
        return p
    }
    private func finish(_ p: VoicePipeline, until extra: () -> Bool = { true }) async throws {
        try await Task.sleep(for: .milliseconds(200))
        let end = Date().addingTimeInterval(15)
        while Date() < end, !((p.state == .listening || p.state == .idle) && extra()) { try await Task.sleep(for: .milliseconds(30)) }
    }

    func testPipelineSavesEachToolResultAsARowAndANewLaunchRestoresTheStep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toolrows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent("timeline.sqlite")
        let rec = TimelineRecorder(store: TimelineStore(url: u))
        let c = ToolCall(id: "k1", name: "echo", args: [ToolArg(key: "text", value: .string("hi"))])
        let backend = MockToolBackend(passes: [[.calls([c])], [.tok("[mood:happy:2]It says hello.")]])
        let big = String(repeating: "R", count: 3000)
        let p = pipeline(backend, tools: [TestTool("echo", maxChars: Int.max, text: big)], speaker: FakeSpeaker())
        await p.attachTimeline(rec)
        p.debugInjectUtterance("check it")
        try await finish(p) { p.conversationHistory.count >= 4 && p.conversationHistory.last?.role == .assistant }
        await rec.flush()
        let rows = try await rec.store.turns()
        XCTAssertEqual(rows.map(\.role), [.user, .tool, .assistant])
        XCTAssertEqual(rows[1].text, big)
        XCTAssertEqual(rows[1].meta.tool?.call, c)
        XCTAssertEqual(p.conversationHistory[2].seq, rows[1].seq, "the live tool entry carries its row")

        await rec.store.close()
        let again = TimelineRecorder(store: TimelineStore(url: u))
        let second = VoicePipeline()
        second.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await second.attachTimeline(again)
        XCTAssertEqual(second.conversationHistory.map(\.role), [.user, .assistant, .tool, .assistant])
        XCTAssertEqual(second.conversationHistory[1].toolCalls, [c])
        XCTAssertEqual(second.conversationHistory[2].toolResult?.text, big)
    }

    func testAParallelStepIsSavedInCallOrderAndRestoredAsOneStep() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toolrows-par-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent("timeline.sqlite")
        let rec = TimelineRecorder(store: TimelineStore(url: u))
        let a = ToolCall(id: "ka", name: "par_a"), b = ToolCall(id: "kb", name: "par_b")
        let backend = MockToolBackend(passes: [[.tok("[mood:curious:2]Checking. "), .calls([b, a])], [.tok("[mood:happy:2]Both done.")]])
        let p = pipeline(backend, tools: [TestTool("par_a", delay: 0.3, text: "A"), TestTool("par_b", delay: 0.1, text: "B")], speaker: FakeSpeaker())
        await p.attachTimeline(rec)
        p.debugInjectUtterance("do both")
        try await finish(p) { p.conversationHistory.count >= 5 && p.conversationHistory.last?.role == .assistant }
        await rec.flush()
        let rows = try await rec.store.turns()
        XCTAssertEqual(rows.map(\.role), [.user, .tool, .tool, .assistant])
        XCTAssertEqual(rows[1...2].map { $0.meta.tool?.call.id }, ["kb", "ka"], "call order, not finishing order")
        XCTAssertEqual(rows[1...2].map(\.text), ["B", "A"])
        await rec.store.close()
        let second = VoicePipeline()
        second.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await second.attachTimeline(TimelineRecorder(store: TimelineStore(url: u)))
        XCTAssertEqual(second.conversationHistory.map(\.role), [.user, .assistant, .tool, .tool, .assistant])
        XCTAssertEqual(second.conversationHistory[1].toolCalls.map(\.id), ["kb", "ka"])
        XCTAssertEqual(second.conversationHistory[1].text, "Checking.")
        XCTAssertEqual(second.conversationHistory[2...3].compactMap { $0.toolResult?.callID }, ["kb", "ka"])
        XCTAssertEqual(second.conversationHistory.chatMessages.map(\.role), p.conversationHistory.chatMessages.map(\.role))
    }

    /// `calculate` through the app: one call, its line is what the next pass reads, the reply is spoken and the call is not.
    func testACalculateCallGivesTheResultLineToTheNextPassAndTheReplyIsSpoken() async throws {
        let c = ToolCall(id: "c1", name: "calculate", args: [ToolArg(key: "expression", value: .string("15% * 84"))])
        let backend = MockToolBackend(passes: [[.calls([c])], [.tok("[mood:happy:2]That is twelve point six.")]])
        let speaker = FakeSpeaker()
        let p = pipeline(backend, speaker: speaker)
        p.debugInjectUtterance("What's 15 percent of 84?")
        try await finish(p) { p.conversationHistory.last?.role == .assistant && p.conversationHistory.count >= 4 }
        XCTAssertEqual(p.conversationHistory.map(\.role), [.user, .assistant, .tool, .assistant])
        XCTAssertEqual(backend.received[1][2].content, #"{"result": "12.6"}"#)
        XCTAssertEqual(p.toolSteps.map { $0.calls.map(\.name) }, [["calculate"]])
        XCTAssertEqual(speaker.scheduledTexts, ["That is twelve point six."])
    }

    func testPipelineRunsTheStepThenContinuesTheReplyAndNothingOfItIsSpoken() async throws {
        let c = ToolCall(id: "k1", name: "echo", args: [ToolArg(key: "text", value: .string("SECRET-ARG"))])
        let backend = MockToolBackend(passes: [[.tok("[mood:curious:2]Let me check. "), .calls([c])], [.tok("[mood:happy:2]It says hello there.")]])
        backend.lastToolCallText = "<tool_call>echo SECRET-ARG</tool_call>"
        let speaker = FakeSpeaker()
        let p = pipeline(backend, tools: [TestTool("echo", text: "SECRET-RESULT")], speaker: speaker)
        p.debugInjectUtterance("check it")
        try await finish(p) { p.conversationHistory.last?.role == .assistant && p.conversationHistory.count >= 4 }
        XCTAssertEqual(p.conversationHistory.map(\.role), [.user, .assistant, .tool, .assistant])
        XCTAssertEqual(p.conversationHistory[1].text, "Let me check.")
        XCTAssertEqual(p.conversationHistory[1].toolCalls.map(\.id), ["k1"])
        XCTAssertEqual(p.conversationHistory[2].toolResult?.text, "SECRET-RESULT")
        XCTAssertEqual(p.conversationHistory[3].text, "It says hello there.")
        XCTAssertEqual(speaker.scheduledTexts, ["Let me check.", "It says hello there."])
        XCTAssertFalse((speaker.scheduledTexts + [p.currentResponse]).joined().contains("SECRET"))
        XCTAssertEqual(backend.received.count, 2)
        XCTAssertEqual(backend.received[1].map(\.role), [.user, .assistant, .tool], "the continuation sees the step")
        XCTAssertEqual(backend.received[1][2].content, "SECRET-RESULT")
        XCTAssertEqual(backend.received[1][1].toolCallText, "<tool_call>echo SECRET-ARG</tool_call>", "the generated call text travels apart from the spoken text")
        XCTAssertEqual(backend.received[1][1].content, "[mood:curious:2]Let me check. ")
        XCTAssertEqual(backend.toolsOffered[0], ["search_memory", "knowledge_search", "calculate", "echo"], "look is not offered while the camera path cannot see; the memory tool, knowledge_search and calculate always are")
        XCTAssertEqual(p.toolSteps.count, 1)
        XCTAssertEqual(p.conversationHistory.transcriptEntries.map(\.text), ["check it", "Let me check.", "echo text=SECRET-ARG -> ok: SECRET-RESULT", "It says hello there."])
    }

    func testFinalResultEndsTheRoundsAndTheNextTurnRendersTheStep() async throws {
        let c = ToolCall(id: "k1", name: "fin")
        let backend = MockToolBackend(passes: [[.calls([c])], [.tok("[mood:calm:2]Done.")], [.tok("[mood:calm:2]Sure.")]])
        let p = pipeline(backend, tools: [TestTool("fin", final: true)], speaker: FakeSpeaker())
        p.debugInjectUtterance("go")
        try await finish(p) { p.conversationHistory.count >= 4 }
        XCTAssertEqual(backend.toolsOffered[1], [], "all results final: the reply is spoken without tools on offer")
        p.debugInjectUtterance("and then?")
        try await finish(p) { p.conversationHistory.count >= 6 }
        XCTAssertEqual(backend.received[2].map(\.role), [.user, .assistant, .tool, .assistant, .user], "the tool step is rendered into the next turn")
        XCTAssertEqual(backend.received[2][1].toolCalls.first?.name, "fin")
    }

    func testRoundsCapStopsOfferingToolsAndIgnoresLaterCalls() async throws {
        let calls = (1...5).map { ToolCall(id: "k\($0)", name: "step") }
        let backend = MockToolBackend(passes: calls.map { [.calls([$0])] } )
        let p = pipeline(backend, tools: [TestTool("step")], speaker: FakeSpeaker())
        p.debugInjectUtterance("loop")
        try await finish(p)
        XCTAssertEqual(p.toolSteps.count, 3)
        XCTAssertEqual(backend.received.count, 4, "three rounds, then one pass without tools")
        XCTAssertEqual(backend.toolsOffered[3], [])
    }

    func testBargeInDuringTheToolsDropsTheStep() async throws {
        let backend = MockToolBackend(passes: [[.calls([ToolCall(id: "k", name: "slow")])], [.tok("never")]])
        let speaker = FakeSpeaker()
        let p = pipeline(backend, tools: [TestTool("slow", delay: 30)], speaker: speaker)
        p.debugInjectUtterance("wait")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(p.state, .processing, "the face thinks while the tools run")
        p.debugInjectUtterance("never mind")
        try await finish(p)
        XCTAssertEqual(p.toolSteps.count, 0)
        XCTAssertFalse(p.conversationHistory.contains { $0.role == .tool }, "a cancelled step is not kept")
    }

    func testLookToolCapturesThroughTheContext() async throws {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(bundle.url(forResource: "red-circle", withExtension: "png") ?? bundle.url(forResource: "red-circle", withExtension: "png", subdirectory: "vision"))
        let cam = CameraService(settings: SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("look-\(UUID().uuidString).json"),
                                                         keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")), observeSystem: false)
        try cam.useFixtureFrames([url], cycleMs: 0)
        let look = LookTool()
        look.enabledProvider = { true }
        XCTAssertTrue(look.enabled)
        let ctx = ToolContext(capture: { side in await cam.newestFrameOffMain(maxSide: side).map { ($0, "fixture") } })
        let r = await loop([look]).run([ToolCall(name: "look")], context: ctx)
        XCTAssertEqual(r[0].kind, .ok)
        XCTAssertFalse(r[0].final, "a picture does not end the tool rounds")
        XCTAssertEqual(r[0].images.count, 1)
        XCTAssertLessThanOrEqual(max(r[0].images[0].width, r[0].images[0].height), VisionImageSize.request)
        let none = await loop([look]).run([ToolCall(name: "look")], context: ToolContext())
        XCTAssertEqual(none[0].kind, .error)
        XCTAssertFalse(none[0].final)
        look.enabledProvider = { false }
        XCTAssertFalse(look.enabled)
    }

    // MARK: `look`, then `knowledge_search`

    private func lookPipeline(_ backend: MockToolBackend) -> VoicePipeline {
        let p = pipeline(backend, speaker: FakeSpeaker())
        p.lookAvailable = { true }
        p.lookFrame = { _ in (VisionImage(width: 2, height: 2, rgb: Data(repeating: 128, count: 12)), "test") }
        return p
    }

    func testALookResultDoesNotEndTheRoundsAndTheNextPassOffersTheTools() async throws {
        let backend = MockToolBackend(passes: [[.calls([ToolCall(id: "l1", name: "look")])],
                                               [.calls([ToolCall(id: "k1", name: "knowledge_search", args: [ToolArg(key: "query", value: .string("tortoise lifespan"))])])],
                                               [.tok("[mood:calm:2]About a hundred years.")]])
        let p = lookPipeline(backend)
        p.debugInjectUtterance("How long do these live?")
        try await finish(p) { p.conversationHistory.count >= 6 }
        XCTAssertEqual(backend.toolsOffered.count, 3)
        XCTAssertEqual(backend.toolsOffered[0], ["look", "search_memory", "knowledge_search", "calculate"])
        XCTAssertEqual(backend.toolsOffered[1], ["look", "search_memory", "knowledge_search", "calculate"], "after the picture the tools are offered again")
        XCTAssertEqual(backend.toolsOffered[2], ["look", "search_memory", "knowledge_search", "calculate"])
        XCTAssertEqual(p.toolSteps.map { $0.calls.map(\.name) }, [["look"], ["knowledge_search"]])
    }

    func testAfterThreeRoundsOfLooksNoToolsAreOffered() async throws {
        let backend = MockToolBackend(passes: (1...4).map { [.calls([ToolCall(id: "l\($0)", name: "look")])] })
        let p = lookPipeline(backend)
        p.debugInjectUtterance("look again")
        try await finish(p)
        XCTAssertEqual(p.toolSteps.count, 3)
        XCTAssertEqual(backend.toolsOffered.count, 4)
        XCTAssertEqual(backend.toolsOffered[3], [], "three rounds, then the reply is spoken with no tools on offer")
    }

    func testTheRequestOfThePassAfterAPictureCarriesTheToolsAndForbidsNoCall() {
        let tools = OpenAIToolFormat().templateTools([LookTool().spec, KnowledgeTool(sources: .init(webReady: { false }, web: { _ in [] }, offline: { _ in nil })).spec])
        for type in [RemoteServerType.llamaCpp, .openAI] {
            var c = RemoteServerConfig(); c.serverType = type
            let body = RemoteOpenAIProvider.requestBody(messages: [], params: .voiceDefault, config: c, thinkingOff: false, tools: tools, callsAllowed: true, openerToken: 151657)
            XCTAssertEqual((body["tools"] as? [Any])?.count, 2, "\(type)")
            XCTAssertNil(body["tool_choice"], "\(type)")
            XCTAssertNil(body["logit_bias"], "\(type)")
        }
    }

    // MARK: Review additions

    func testGroupSerializesOnTheActualReturnOfRun() async {
        // `deaf` ignores cancellation: after its timeout the call is over but `run` never returns, so its group stays held.
        let l = loop([DeafTool(group: "g"), TestTool("next", timeout: 0.4, group: "g")])
        var r: [ToolResult] = []
        let t = await elapsed { r = await l.run([call("deaf"), call("next")], context: ToolContext()) }
        XCTAssertEqual(r.map(\.kind), [.timeout, .timeout])
        XCTAssertTrue(r[1].text?.contains("still running") ?? false, r[1].text ?? "")
        XCTAssertLessThan(t, 1.5)
        // A group member that returns promptly releases the group for the next call.
        let l2 = loop([TestTool("a", delay: 0.3, group: "g"), TestTool("b", group: "g")])
        let r2 = await l2.run([call("a"), call("b")], context: ToolContext())
        XCTAssertEqual(r2.map(\.kind), [.ok, .ok])
    }

    func testCallWaitingOnItsGroupIsCancelledNotTimedOut() async {
        let l = loop([DeafTool(group: "g"), TestTool("next", timeout: 5, group: "g")])
        let task = Task { await l.run([call("deaf"), call("next")], context: ToolContext()) }
        try? await Task.sleep(for: .milliseconds(600))   // deaf timed out (0.3 s) and still holds the group; next is waiting
        l.cancel()
        let r = await task.value
        XCTAssertEqual(r.map(\.kind), [.timeout, .cancelled])
    }

    func testCancelBeforeAStepIsSetIsHarmless() async {
        let l = loop([TestTool("t", delay: 0.1)])
        l.cancel()   // nothing running
        var r = await l.run([call("t")], context: ToolContext())
        XCTAssertEqual(r.first?.kind, .ok, "an earlier cancel() does not poison the next step")
        let task = Task { () -> [ToolResult] in
            try? await Task.sleep(for: .milliseconds(50))
            return await l.run([self.call("t")], context: ToolContext())
        }
        task.cancel()   // cancelled before the step starts
        r = await task.value
        XCTAssertEqual(r.first?.kind, .cancelled)
    }

    func testPromptFitterDropsAnOlderPlainStepBeforeTheStepHoldingAPicture() {
        let pad = String(repeating: "w ", count: 30)
        let turns = [turn("user", "q", group: 1),
                     turn("asst", "call0", group: 1, step: 1), turn("tool", "r0 \(pad)", group: 1, step: 1),
                     turn("asst", "call1", group: 1, step: 2), turn("tool", "r1", group: 1, step: 2, images: 5),
                     turn("asst", "call2", group: 1, step: 3), turn("tool", "r2", group: 1, step: 3)]
        let inp = PromptFitter.Input(systemHead: "<sys> ", persona: "p", protectedSuffix: "", systemTail: " <end>\n", turns: turns, protectedFrom: 4, generationPrefix: "<a> ")
        let out = PromptFitter.fit(inp, budget: 40, count: words)
        XCTAssertEqual(out.turns.map(\.step), [nil, 2, 2, 3, 3], "the plain step goes whole; the picture step and the newest step stay")
        XCTAssertFalse(out.imagesCollapsed)
        XCTAssertEqual(out.turns[2].imageTokens, 5)
    }

    func testFaceThinksWhileTheToolsRun() async throws {
        let backend = MockToolBackend(passes: [[.calls([ToolCall(id: "k", name: "slow")])], [.tok("[mood:calm:2]Done.")]])
        let p = pipeline(backend, tools: [TestTool("slow", delay: 0.8)], speaker: FakeSpeaker())
        p.debugInjectUtterance("go")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(PipelinePhase(p.state), .thinking, "no speech yet: the face shows thinking while the tool runs")
        try await finish(p) { p.conversationHistory.count >= 4 }
    }

    func testToolCallTextStaysApartFromTheSpokenText() {
        var h: [ConversationMessage] = []
        h.appendUserMessage("q")
        let s = step("c1")
        h.appendToolStep(text: "Checking.", rawText: "[mood:calm:2]Checking.", calls: s.calls, callText: "<tool_call>look</tool_call>", results: s.results)
        let chat = h.chatMessages
        XCTAssertEqual(chat[1].content, "[mood:calm:2]Checking.")
        XCTAssertEqual(chat[1].toolCallText, "<tool_call>look</tool_call>")
        let back = try? JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(chat[1]))
        XCTAssertEqual(back, chat[1])
        let old = try? JSONDecoder().decode(ChatMessage.self, from: Data(#"{"role":"assistant","content":"x"}"#.utf8))
        XCTAssertNil(old?.toolCallText, "older messages decode without it")
        let inp = ChatTemplates.chatml.fitInput(persona: "p", protectedSuffix: "", history: chat, thinking: .off)
        XCTAssertEqual(inp.turns[1].sizeExtra, "<tool_call>look</tool_call>")
    }

    func testLookResultSaysWhenThePictureWasTaken() async {
        let look = LookTool()
        let img = VisionImage(width: 2, height: 2, rgb: Data(repeating: 9, count: 12))
        let r = await look.run(ToolCall(name: "look"), context: ToolContext(capture: { _ in (img, "fixture") }))
        XCTAssertEqual(r.text, LookToolText.resultNote)
        XCTAssertEqual(LookToolText.resultNote, "Here is the picture the camera just took. Answer the user from it; the picture is the result, so do not call the tool again.")
    }
}
