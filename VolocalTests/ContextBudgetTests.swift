import XCTest
@testable import Volocal

/// C03 part 1 (context plan 4.1): the budget arithmetic, the remote window lookup, the per-message counts and `meta.tokens`.
// target: sim (pure arithmetic, parsing, SQLite and a loopback server: no model, audio, thermal, lock or performance dependency)
@MainActor
final class ContextBudgetTests: XCTestCase {
    private func budget(n: Int = 36_864, sys: Int = 190, rul: Int = 0, tools: Int = 0, mem: Int = 0, rec: Int = 0, reply: Int = 160, tmpl: Int = 0, h: Int = 0) -> ContextBudget {
        ContextBudget(window: n, system: sys, rules: rul, tools: tools, memory: mem, recall: rec, reply: reply, template: tmpl, history: h)
    }

    // MARK: H

    func testHistoryRoomIsWhatTheTermsLeave() {
        XCTAssertEqual(budget().historyRoom, 36_864 - 190 - 160)
        XCTAssertEqual(budget(tools: 300).historyRoom, 36_864 - 190 - 160 - 300)
        // Every term lowers H by exactly its own size.
        let base = budget().historyRoom
        XCTAssertEqual(base - budget(sys: 290).historyRoom, 100)
        XCTAssertEqual(base - budget(rul: 40).historyRoom, 40)
        XCTAssertEqual(base - budget(tools: 55).historyRoom, 55)
        XCTAssertEqual(base - budget(mem: 700).historyRoom, 700)
        XCTAssertEqual(base - budget(rec: 90).historyRoom, 90)
        XCTAssertEqual(base - budget(reply: 260).historyRoom, 100)
        XCTAssertEqual(base - budget(tmpl: 25).historyRoom, 25)
        XCTAssertEqual(base - budget(n: 36_764).historyRoom, 100)
        XCTAssertEqual(budget(sys: 1, rul: 2, tools: 3, mem: 4, rec: 5, reply: 6, tmpl: 7).historyRoom, 36_864 - 28)
    }

    func testFreeIsHMinusHistoryInUse() {
        let b = budget(tools: 100, tmpl: 20, h: 5_000)
        XCTAssertEqual(b.free, b.historyRoom - 5_000)
        XCTAssertEqual(budget(n: 1_000, sys: 600, reply: 300, h: 200).free, 100 - 200, "free goes negative when the history in use is over H")
    }

    func testRoomNeverBelowZero() {
        XCTAssertEqual(budget(n: 500, sys: 400, reply: 300).historyRoom, 0)
    }

    func testReplyReserveFollowsTheUsersSettings() {
        var p = SamplingParams.voiceDefault
        p.maxTokens = 160; p.thinkBudget = 512
        XCTAssertEqual(ContextBudget.replyReserve(p, thinking: .off), 160)
        XCTAssertEqual(ContextBudget.replyReserve(p, thinking: .on), 672)
        p.maxTokens = 300
        XCTAssertEqual(ContextBudget.replyReserve(p, thinking: .off), 300)
    }

    func testLineShowsEveryTerm() {
        let l = budget(sys: 190, rul: 10, tools: 120, mem: 800, rec: 60, reply: 160, tmpl: 30, h: 1_000).line
        for part in ["n 36864", "sys 190", "rules 10", "tools 120", "mem 800", "rec 60", "R 160", "T 30", "H \(36_864 - 1_370)", "h 1000"] {
            XCTAssertTrue(l.contains(part), "\(part) in \(l)")
        }
    }

    // MARK: Remote window

    func testRemoteWindowOrder() {
        XCTAssertEqual(RemoteWindow.resolve(reported: 8_192, user: 4_096, local: 36_864, planned: 20_000), ResolvedWindow(tokens: 8_192, source: .server))
        XCTAssertEqual(RemoteWindow.resolve(reported: nil, user: 4_096, local: 36_864, planned: 20_000), ResolvedWindow(tokens: 4_096, source: .user))
        XCTAssertEqual(RemoteWindow.resolve(reported: nil, user: 0, local: 36_864, planned: 20_000), ResolvedWindow(tokens: 36_864, source: .local))
        XCTAssertEqual(RemoteWindow.resolve(reported: nil, user: 0, local: nil, planned: 20_000), ResolvedWindow(tokens: 20_000, source: .planned))
        XCTAssertEqual(RemoteWindow.resolve(reported: 0, user: 0, local: nil, planned: 20_000).source, .planned, "a reported 0 is not a window")
    }

    func testServerReportsOfEachDialectAreRead() {
        XCTAssertEqual(RemoteWindow.parseProps(["default_generation_settings": ["n_ctx": 16_384]]), 16_384)
        XCTAssertEqual(RemoteWindow.parseProps(["n_ctx": 2_048]), 2_048)
        XCTAssertEqual(RemoteWindow.parseProps(["n_ctx": 8_192, "total_slots": 2]), 4_096, "a total across slots is split")
        XCTAssertNil(RemoteWindow.parseProps(["x": 1]))
        XCTAssertEqual(RemoteWindow.parseOllamaShow(["model_info": ["general.architecture": "llama", "llama.context_length": 131_072, "other.context_length": 5]]), 131_072)
        XCTAssertEqual(RemoteWindow.parseOllamaShow(["model_info": ["qwen2.context_length": 32_768]]), 32_768)
        XCTAssertNil(RemoteWindow.parseOllamaShow(["model_info": ["general.architecture": "llama"]]))
        XCTAssertEqual(RemoteWindow.parseLMStudio(["loaded_context_length": 8_000, "max_context_length": 32_000]), 8_000)
        XCTAssertEqual(RemoteWindow.parseLMStudio(["max_context_length": 32_000]), 32_000)
        let models = [RemoteModelInfo(id: "a", nCtx: 4_096), RemoteModelInfo(id: "b", nCtx: 8_192)]
        XCTAssertEqual(RemoteWindow.parseModels(models, model: "b"), 8_192)
        XCTAssertNil(RemoteWindow.parseModels(models, model: "zzz"), "several models and none is the configured one: no answer")
        XCTAssertEqual(RemoteWindow.parseModels([models[0]], model: "zzz"), 4_096)
    }

    func testFetchAsksTheServer() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        func body(_ s: String) -> [LoopbackServer.Step] {
            [.send(LoopbackServer.head("200 OK", type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: \(s.utf8.count)\r\nConnection: close")), .send(s), .close]
        }
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base + "/v1"
        server.steps = body(#"{"data":[{"id":"local","meta":{"n_ctx":4096}}]}"#)
        let fromModels = await RemoteWindow.fetch(config: cfg)
        XCTAssertEqual(fromModels, 4_096)
        server.steps = body(#"{"data":[{"id":"local"}],"default_generation_settings":{"n_ctx":6144}}"#)
        let fromProps = await RemoteWindow.fetch(config: cfg)
        XCTAssertEqual(fromProps, 6_144)
        // Two slots: /props reports one slot's context, /v1/models the total. The slot's is the conversation's window.
        server.steps = body(#"{"default_generation_settings":{"n_ctx":4096},"total_slots":2,"data":[{"id":"local","meta":{"n_ctx":8192}}]}"#)
        let perSlot = await RemoteWindow.fetch(config: cfg)
        XCTAssertEqual(perSlot, 4_096)
        server.steps = body(#"{"data":[{"id":"local"}]}"#)
        let none = await RemoteWindow.fetch(config: cfg)
        XCTAssertNil(none)
    }

    func testAFailedLookupIsNotAskedAgainUntilRefreshed() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        server.steps = [.send(LoopbackServer.head("200 OK", type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: 2\r\nConnection: close")), .send("{}"), .close]
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base + "/v1"
        RemoteWindowLookup.forget()
        let first = await RemoteWindowLookup.reported(cfg)
        XCTAssertNil(first)
        let asked = server.requests.count
        XCTAssertGreaterThan(asked, 0)
        _ = await RemoteWindowLookup.reported(cfg)
        _ = await RemoteWindowLookup.reported(cfg)
        XCTAssertEqual(server.requests.count, asked, "redraws do not probe the network")
        _ = await RemoteWindowLookup.reported(cfg, refresh: true)
        XCTAssertGreaterThan(server.requests.count, asked)
    }

    func testAnUnreportedLookupIsRetriedWhenARemoteTurnStarts() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        server.steps = [.send(LoopbackServer.head("200 OK", type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: 2\r\nConnection: close")), .send("{}"), .close]
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base + "/v1"
        RemoteWindowLookup.forget()
        _ = await RemoteWindowLookup.reported(cfg)
        let asked = server.requests.count
        let body = #"{"default_generation_settings":{"n_ctx":4096},"total_slots":1}"#
        server.steps = [.send(LoopbackServer.head("200 OK", type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: \(body.utf8.count)\r\nConnection: close")), .send(body), .close]
        RemoteWindowLookup.retryIfUnreported(cfg)   // what a remote turn's start does
        for _ in 0..<100 where server.requests.count == asked { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(200))
        let now = await RemoteWindowLookup.reported(cfg)
        XCTAssertEqual(now, 4_096, "the server came up: the next answer is its window")
    }

    func testWindowOfTheConversationFollowsTheMode() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        server.steps = [.send(LoopbackServer.head("200 OK", type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: 2\r\nConnection: close")), .send("{}"), .close]
        let store = SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("c03-\(UUID().uuidString).json"),
                                  keychain: Keychain(service: "c03-test-\(UUID().uuidString)"))
        store.llm.remote.baseURL = server.base + "/v1"
        let llm = LLMManager()
        let local = await llm.resolvedWindow(settings: store)
        XCTAssertEqual(local.tokens, llm.local.contextTokens, "local only: the local context")
        store.llm.mode = .remotePreferredWithLocalFallback
        RemoteWindowLookup.forget()
        let auto = await llm.resolvedWindow(settings: store, refresh: true)
        XCTAssertEqual(auto.tokens, llm.local.contextTokens, "nothing reported, nothing entered: the local n")
        XCTAssertTrue(auto.source == .planned || auto.source == .local)
        store.llm.remote.contextWindow = 12_000
        let user = await llm.resolvedWindow(settings: store, refresh: true)
        XCTAssertEqual(user, ResolvedWindow(tokens: 12_000, source: .user))
    }

    func testRemoteContextWindowSettingIsStoredAndValidated() throws {
        let store = SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("c03s-\(UUID().uuidString).json"),
                                  keychain: Keychain(service: "c03s-test-\(UUID().uuidString)"))
        XCTAssertEqual(store.llm.remote.contextWindow, 0)
        try store.set(key: "llm.remote.contextWindow", value: 8192)
        XCTAssertEqual(store.llm.remote.contextWindow, 8192)
        XCTAssertThrowsError(try store.set(key: "llm.remote.contextWindow", value: -1))
        XCTAssertThrowsError(try store.set(key: "llm.remote.contextWindow", value: 1.5))
        let data = try JSONEncoder().encode(store.llm.remote)
        XCTAssertEqual(try JSONDecoder().decode(RemoteServerConfig.self, from: data).contextWindow, 8192)
        let old = try JSONDecoder().decode(RemoteServerConfig.self, from: Data(#"{"baseURL":"http://x/v1"}"#.utf8))
        XCTAssertEqual(old.contextWindow, 0, "a saved config from before has no window")
    }

    // MARK: Message counts

    /// The window and the fitter get the same numbers whether a message carries its count or is tokenised now.
    func testCachedCountsGiveTheSamePrompts() async {
        let fresh = await PromptUnchangedTests.prompts()
        let cached = await PromptUnchangedTests.prompts(prepare: { var m = $0; m.tokens = PromptUnchangedTests.count(m.content); m.tokenizer = "injected"; return m })
        XCTAssertEqual(fresh, cached)
    }

    func testOnlyNewTextIsTokenised() async {
        var a = ChatMessage(role: .user, content: "one two three"); a.tokens = 3; a.tokenizer = "m.gguf"
        var b = ChatMessage(role: .assistant, content: "four five"); b.tokens = 2; b.tokenizer = "other.gguf"   // counted by another model
        let c = ChatMessage(role: .user, content: "six seven eight nine")
        var counted: [String] = []
        let counts = await ContextBudget.messageTokens([a, b, c], tokenizer: "m.gguf", imageTokens: { _ in 0 }, count: { counted.append($0); return $0.split(separator: " ").count })
        XCTAssertEqual(counts, [3, 2, 4])
        XCTAssertEqual(counted, ["four five", "six seven eight nine"], "the cached message is not tokenised again; one from another tokenizer is")
    }

    func testImagesCountAtTheirCostAndNoTokenizerMeansNoCache() async {
        var m = ChatMessage(role: .user, content: "look"); m.tokens = 1; m.tokenizer = "m"
        let img = ChatMessage(role: .user, content: "see", images: [VisionImage(width: 2, height: 2, rgb: Data(count: 12))])
        var counted = 0
        let counts = await ContextBudget.messageTokens([m, img], tokenizer: nil, imageTokens: { $0.images.isEmpty ? 0 : 258 }, count: { _ in counted += 1; return 1 })
        XCTAssertEqual(counts, [1, 259])
        XCTAssertEqual(counted, 2)
    }

    func testChatMessageEqualityIgnoresTheCache() {
        var a = ChatMessage(role: .user, content: "hi")
        let b = a
        a.tokens = 5; a.tokenizer = "x"
        XCTAssertEqual(a, b)
        XCTAssertNil(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(a)).tokens, "the cache is not encoded")
    }

    func testCollapsingAnImageTurnClearsItsCount() {
        var m = ChatMessage(role: .user, content: "what is this", images: [VisionImage(width: 2, height: 2, rgb: Data(count: 12))]); m.tokens = 4; m.tokenizer = "m"
        let newer = ChatMessage(role: .user, content: "and now", images: [VisionImage(width: 2, height: 2, rgb: Data(count: 12))])
        let out = ImageHistory.collapseOlder([m, ChatMessage(role: .assistant, content: "ok"), newer])
        XCTAssertNil(out[0].tokens, "its text changed, so its count no longer applies")
        XCTAssertEqual(out[0].content, "(camera image) what is this")
        XCTAssertEqual(ImageHistory.collapseAll([m])[0].tokens, nil)
    }

    func testEstimateNeverUndercountsWithoutARatio() {
        XCTAssertEqual(ContextBudget.estimate("héllo wörld", charsPerToken: nil), "héllo wörld".utf8.count)
        XCTAssertEqual(ContextBudget.estimate("", charsPerToken: nil), 0)
        XCTAssertEqual(ContextBudget.estimate(String(repeating: "a", count: 10), charsPerToken: 4), 3)
        var m = ConversationMessage(role: .user, text: String(repeating: "a", count: 40)); m.tokens = 10
        XCTAssertEqual(ContextBudget.charsPerToken([m, ConversationMessage(role: .assistant, text: "no count")]), 4)
        XCTAssertNil(ContextBudget.charsPerToken([ConversationMessage(role: .assistant, text: "no count")]))
    }

    func testTheHistoryCarriesItsCountToTheProvider() {
        var m = ConversationMessage(role: .user, text: "hello", rawText: nil); m.tokens = 1; m.tokenizer = "m"
        var a = ConversationMessage(role: .assistant, text: "hi", rawText: "[mood:happy:2] hi"); a.tokens = 7; a.tokenizer = "m"
        let chat = [m, a].chatMessages
        XCTAssertEqual(chat.map(\.tokens), [1, 7])
        XCTAssertEqual(chat[1].content, "[mood:happy:2] hi", "the count is of the text the prompt carries")
    }

    // MARK: The server's usage

    func testUsageIsReadFromAChunk() {
        let u = RemoteUsage(["prompt_tokens": 120, "completion_tokens": 40, "completion_tokens_details": ["reasoning_tokens": 15]])
        XCTAssertEqual(u, RemoteUsage(promptTokens: 120, completionTokens: 40, reasoningTokens: 15))
        XCTAssertNil(RemoteUsage(["total_tokens": 3]))
        XCTAssertNil(RemoteUsage(["prompt_tokens": 5, "completion_tokens": 2])?.reasoningTokens)
    }

    func testReplyCountIsCompletionLessReasoning() {
        XCTAssertEqual(RemoteCountLedger.replyTokens(RemoteUsage(completionTokens: 40, reasoningTokens: 15), thinks: true), 25)
        XCTAssertEqual(RemoteCountLedger.replyTokens(RemoteUsage(completionTokens: 40), thinks: false), 40)
        XCTAssertNil(RemoteCountLedger.replyTokens(RemoteUsage(completionTokens: 40), thinks: true), "reasoning unreported and the model thinks: nothing is written")
        XCTAssertNil(RemoteCountLedger.replyTokens(RemoteUsage(completionTokens: 10, reasoningTokens: 10), thinks: true))
        XCTAssertNil(RemoteCountLedger.replyTokens(RemoteUsage(promptTokens: 9), thinks: false))
    }

    func testUserCountIsThePromptGrowthLessTheReply() {
        var l = RemoteCountLedger()
        let first = l.note(RemoteUsage(promptTokens: 200, completionTokens: 30), thinks: false)
        XCTAssertEqual(first.reply, 30)
        XCTAssertNil(first.user, "the first turn has no previous turn to subtract")
        let second = l.note(RemoteUsage(promptTokens: 255, completionTokens: 20), thinks: false)
        XCTAssertEqual(second.user, 255 - 200 - 30)
        XCTAssertEqual(second.reply, 20)
        let third = l.note(RemoteUsage(promptTokens: 300, completionTokens: 12), thinks: false)
        XCTAssertEqual(third.user, 300 - 255 - 20)
        l.forget()
        XCTAssertNil(l.note(RemoteUsage(promptTokens: 400, completionTokens: 5), thinks: false).user, "a reset conversation starts over")
        // A turn whose reply cannot be counted breaks the chain.
        _ = l.note(RemoteUsage(promptTokens: 450, completionTokens: 5), thinks: true)
        XCTAssertNil(l.note(RemoteUsage(promptTokens: 500, completionTokens: 5), thinks: false).user)
    }

    func testTheProviderAsksForTheUsageOfAStreamAndKeepsIt() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        let last = #"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":77,"completion_tokens":9,"completion_tokens_details":{"reasoning_tokens":4}}}"#
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("Hello there.")), .send("data: \(last)\n\n"), .send("data: [DONE]\n\n"), .close]
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base + "/v1"
        let remote = RemoteOpenAIProvider(config: { cfg }, systemPrompt: { "sys" }, thinkingOff: { true })
        for try await _ in remote.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: SamplingParams.voiceDefault) {}
        XCTAssertEqual(remote.lastStats.usage, RemoteUsage(promptTokens: 77, completionTokens: 9, reasoningTokens: 4))
        let body = String(decoding: remote.debugLastRequestBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains(#""stream_options":{"include_usage":true}"#), "the request asks the server for its token counts")
        // The calibration of the remote cut reads that usage: its prompt tokens less what the request's parts counted to, per message.
        let usage = try XCTUnwrap(remote.lastStats.usage?.promptTokens)
        XCTAssertNotNil(usage)
        // Two requests of different sizes give the framing per message and the fixed part; one size gives nothing, and what the reports prove is then their own.
        let two = try XCTUnwrap(RemoteHistoryCut.framing(samples: [FramingSample(messages: 14, extra: 77), FramingSample(messages: 16, extra: 87)]))
        XCTAssertEqual(two.perMessage, 5.0, accuracy: 1e-9); XCTAssertEqual(two.fixed, 7)
        XCTAssertNil(RemoteHistoryCut.framing(samples: [FramingSample(messages: 14, extra: 77)]))
        XCTAssertEqual(RemoteHistoryCut.proven(samples: [FramingSample(messages: 14, extra: 77)]) ?? 0, 5.5, accuracy: 1e-9)
        // the widest pair is used, and a fit that would count less than a report held proved is not used
        let wide = [FramingSample(messages: 14, extra: 77), FramingSample(messages: 16, extra: 87), FramingSample(messages: 80, extra: 407)]
        let w = try XCTUnwrap(RemoteHistoryCut.framing(samples: wide))
        XCTAssertEqual(w.perMessage, (407.0 - 77) / 66, accuracy: 1e-9)
        XCTAssertNil(RemoteHistoryCut.framing(samples: [FramingSample(messages: 14, extra: 77), FramingSample(messages: 40, extra: 400), FramingSample(messages: 80, extra: 407)]),
                     "the middle report is above the line through the ends: the fit would count less than it proved")
    }

    func testAServerThatRejectsStreamOptionsIsAskedAgainWithoutThemAndRemembered() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        server.stepsFor = { request in
            if request.contains("stream_options") {
                return [.send(LoopbackServer.head("400 Bad Request", type: "application/json") + #"{"error":{"message":"unknown field: stream_options"}}"#), .close]
            }
            return [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("Hello there.", finish: "stop")), .send("data: [DONE]\n\n"), .close]
        }
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base + "/v1"
        let remote = RemoteOpenAIProvider(config: { cfg }, systemPrompt: { "sys" }, thinkingOff: { true })
        var text = ""
        for try await e in remote.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: SamplingParams.voiceDefault) {
            if case .token(let t) = e { text += t }
        }
        XCTAssertEqual(text, "Hello there.", "the reply still streams")
        XCTAssertEqual(server.requests.count, 2, "once with the field, once without")
        XCTAssertTrue(server.requests[0].contains("stream_options"))
        XCTAssertFalse(server.requests[1].contains("stream_options"))
        // The next request to this endpoint goes without the field at once.
        for try await _ in remote.streamResponse(messages: [ChatMessage(role: .user, content: "again")], params: SamplingParams.voiceDefault) {}
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertFalse(server.requests[2].contains("stream_options"), "remembered for the endpoint")
    }

    // MARK: The snapshot follows the settings

    func testWithoutAModelTheBudgetFollowsThePersonaAndTheReplySetting() async {
        let p = LocalLlamaProvider()
        p.persona = "short"
        let a = await p.budgetSnapshot(window: 4_096)
        XCTAssertFalse(a.measured)
        p.persona = String(repeating: "longer persona text ", count: 20)
        var s = SamplingParams.voiceDefault
        s.maxTokens = 321
        p.setSampling(s)
        let b = await p.budgetSnapshot(window: 4_096)
        XCTAssertGreaterThan(b.budget.system, a.budget.system)
        XCTAssertEqual(b.budget.reply, 321)
        XCTAssertEqual(b.budget.window, 4_096)
    }

    // MARK: meta.tokens

    private func recorder() async -> (TimelineRecorder, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("c03-\(UUID().uuidString)").appendingPathComponent("timeline.sqlite")
        let r = TimelineRecorder(store: TimelineStore(url: url))
        await r.open()
        return (r, url.deletingLastPathComponent())
    }

    func testTokensAreWrittenIntoTheRowsMetaAndRestored() async throws {
        let (r, dir) = await recorder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try XCTUnwrap(r.recordUser("hello there"))
        let a = try XCTUnwrap(r.recordAssistant("[mood:happy:2] hi", raw: nil, meta: TurnMeta(mood: "happy:2", model: "m.gguf", route: "local")))
        r.recordTokens(seq: u.seq, tokens: 2, tokenizer: "m.gguf")
        r.recordTokens(seq: a.seq, tokens: 9, tokenizer: "m.gguf")
        await r.flush()
        let rows = try await r.store.lastTurns(limit: 2)
        XCTAssertEqual(rows.map(\.meta.tokens), [2, 9])
        XCTAssertEqual(rows[1].meta.mood, "happy:2", "the other meta fields are kept")
        XCTAssertEqual(rows[1].meta.tokenizer, "m.gguf")
        let window = await r.restoreWindow(tokens: 36_864)
        XCTAssertEqual(window.map(\.tokens), [2, 9])
        XCTAssertEqual(window.map(\.tokenizer), ["m.gguf", "m.gguf"])
    }

    func testAReplyCutShortIsSavedWithItsCount() async throws {
        let (r, dir) = await recorder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = VoicePipeline()
        p.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await p.attachTimeline(r)
        p.debugTokenCounter = ({ $0.split(separator: " ").count }, "injected.gguf")
        p.currentResponse = "Sure, I was about to"
        p.testSetState(.processing)
        p.resetChat()   // cuts the reply in flight, the way a barge-in or a cancel does
        await r.flush()
        let rows = try await r.store.lastTurns(limit: 3)
        let cut = try XCTUnwrap(rows.first { $0.role == .assistant })
        XCTAssertEqual(cut.meta.interrupted, true)
        XCTAssertEqual(cut.meta.tokens, 5, "a cut reply's row is counted like any other")
        XCTAssertEqual(cut.meta.tokenizer, "injected.gguf")
    }

    func testEveryRowOfAToolStepIsSavedWithItsCount() async throws {
        let (r, dir) = await recorder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = VoicePipeline()
        await p.attachTimeline(r)
        p.debugTokenCounter = ({ $0.split(separator: " ").count }, "injected.gguf")
        r.recordUser("what did I say")
        let c = ToolCall(id: "c1", name: "search_memory")
        let rows = r.recordToolStep(calls: [c], results: [ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: "one two three")], prose: "", rawProse: nil, callText: nil)
        p.countToolRows(rows)
        await r.flush()
        let saved = try await r.store.lastTurns(limit: 3)
        let tool = try XCTUnwrap(saved.first { $0.role == .tool })
        XCTAssertEqual(tool.meta.tokens, 3)
        XCTAssertEqual(tool.meta.tokenizer, "injected.gguf")
    }

    func testTheWindowIsWhatTheFitterLeftWhenItDroppedTurnsTheWindowKept() {
        let p = LocalLlamaProvider()
        var conv: [ChatMessage] = []
        for i in 0..<8 { conv.append(ChatMessage(role: i % 2 == 0 ? .user : .assistant, content: "m\(i)")) }
        func turn(_ source: Int) -> PromptFitter.Turn { var t = PromptFitter.Turn(head: "", body: "", tail: ""); t.source = source; return t }
        // The window started at 2 and held 6 messages; the fitter dropped the oldest exchange (2) and kept the last 4.
        let fit = PromptFitter.Output(prompt: "", tokens: 0, droppedTurns: 2, personaTruncated: false, newestTurnTruncated: false, turns: (2..<6).map(turn))
        p.adoptFittedWindow(conversation: conv, windowStart: 2, fit: fit)
        XCTAssertEqual(p.historyStart, 4, "the window starts at the first message the prompt holds")
        XCTAssertEqual(p.lastHistoryKept, 4, "kept is the number of messages in the prompt")
        XCTAssertEqual(p.historyAnchor, "user|m4")
        // Nothing dropped: the window state is left as it is.
        let same = PromptFitter.Output(prompt: "", tokens: 0, droppedTurns: 0, personaTruncated: false, newestTurnTruncated: false, turns: (0..<8).map(turn))
        p.adoptFittedWindow(conversation: conv, windowStart: 0, fit: same)
        XCTAssertEqual(p.historyStart, 4)
    }

    func testMergedAndPictureMessagesDoNotTakeARowsCount() {
        var rows: [ConversationMessage] = []
        let first = TimelineTurn(seq: 1, id: UUID(), ts: Date(), role: .user, text: "one", raw: nil, meta: TurnMeta(tokens: 1, tokenizer: "m"))
        let second = TimelineTurn(seq: 2, id: UUID(), ts: Date(), role: .user, text: "two", raw: nil, meta: TurnMeta(tokens: 1, tokenizer: "m"))
        rows.appendRestored(first)
        XCTAssertEqual(rows[0].tokens, 1)
        rows.appendRestored(second)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows[0].tokens, "two utterances merged: the text changed")
        var pics: [ConversationMessage] = []
        pics.appendRestored(TimelineTurn(seq: 3, id: UUID(), ts: Date(), role: .user, text: "what", raw: nil, meta: TurnMeta(image: true, tokens: 1, tokenizer: "m")))
        XCTAssertNil(pics[0].tokens)
    }
}
