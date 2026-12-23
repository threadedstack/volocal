import XCTest
@testable import Volocal

/// Scripted remote backend: steps run in order; `.hang` waits until cancelled.
@MainActor
final class FakeRemote: RoutableRemote {
    enum Step { case tok(String), calls([ToolCall]), reasoning, wait(Int), fail(Error), end, hang }
    nonisolated var backendID: String { "remote" }
    var isReady = true
    var script: [Step] = []
    var onStall: ((RemoteStall) -> Void)?
    var cancelled = 0, requests = 0, prewarms = 0
    /// What each request carried (tests: tools and tool history reach every path).
    var toolsSeen: [[ToolSpec]] = [], messagesSeen: [[ChatMessage]] = []
    var prewarmResult = true
    func prewarm() async -> Bool { prewarms += 1; return prewarmResult }
    func cancel() { cancelled += 1 }
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        requests += 1
        toolsSeen.append(tools); messagesSeen.append(messages)
        let steps = script
        return AsyncThrowingStream { c in
            let t = Task { @MainActor in
                for s in steps {
                    if Task.isCancelled { break }
                    switch s {
                    case .tok(let x): c.yield(.token(x))
                    case .calls(let x): c.yield(.toolCalls(x))
                    case .reasoning: c.yield(.reasoning)
                    case .wait(let ms): try? await Task.sleep(for: .milliseconds(ms))
                    case .fail(let e): c.finish(throwing: e); return
                    case .end: c.finish(); return
                    case .hang: while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                    }
                }
                c.finish()
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
}

@MainActor
final class FakeLocal: RoutableLocal {
    nonisolated var backendID: String { "local" }
    var isReady = true
    var supportsHedge = true
    var reply = ["Local ", "answer."]
    /// A step with calls after the text, and the markup the model generated for it (`lastToolCallText`).
    var calls: [ToolCall] = []
    var lastToolCallText: String?
    var continuationThrows = false
    var fresh = 0, continuations: [String] = [], warms: [String?] = [], warmCancels = 0, cancels = 0
    var toolsSeen: [[ToolSpec]] = [], messagesSeen: [[ChatMessage]] = [], warmTools: [[ToolSpec]] = [], continuationTools: [[ToolSpec]] = []
    func cancel() { cancels += 1 }
    func cancelWarm() { warmCancels += 1 }
    func finishWarm() async {}
    func warm(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String?) { warms.append(prefix); warmTools.append(tools) }
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        fresh += 1
        toolsSeen.append(tools); messagesSeen.append(messages)
        return stream()
    }
    func streamContinuation(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String) -> AsyncThrowingStream<LLMEvent, Error> {
        continuations.append(prefix); continuationTools.append(tools); messagesSeen.append(messages)
        if continuationThrows { return AsyncThrowingStream { $0.finish(throwing: LocalLlamaProvider.ContinuationError.unsupported) } }
        return stream()
    }
    private func stream() -> AsyncThrowingStream<LLMEvent, Error> {
        let r = reply
        let calls = calls
        return AsyncThrowingStream { c in for t in r { c.yield(.token(t)) }; if !calls.isEmpty { c.yield(.toolCalls(calls)) }; c.finish() }
    }
}

// target: sim
@MainActor
final class FallbackTests: XCTestCase {
    var local = FakeLocal()
    var remote = FakeRemote()
    var mode = LLMMode.remotePreferredWithLocalFallback
    var statuses: [String] = []
    var begun = 0
    var prefix = "Hello there. How are "
    var drained = false
    var remoteBuilt = 0

    private func router(budget: TimeInterval = 0.3) -> LLMRouter {
        let r = LLMRouter(local: local, makeRemote: { [unowned self] in self.remoteBuilt += 1; return self.remote },
                          mode: { [unowned self] in self.mode }, firstContentBudget: { budget })
        r.hedgeDelay = 0.1
        r.reasoningBudget = 0.5
        r.setStatus = { [unowned self] k, d in self.statuses.append("\(k.rawValue):\(d)") }
        r.hooks = RouteHooks(settle: { _ in }, segmentsBegun: { [unowned self] in self.begun },
                             peekPrefix: { [unowned self] in self.prefix }, commitPrefix: { [unowned self] in self.prefix },
                             audioNearlyDrained: { [unowned self] in self.drained })
        return r
    }

    private func collect(_ r: LLMRouter) async throws -> [LLMEvent] {
        var ev: [LLMEvent] = []
        for try await e in r.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: .voiceDefault) { ev.append(e) }
        return ev
    }
    private func text(_ ev: [LLMEvent]) -> String { ev.compactMap { if case .token(let t) = $0 { return t } else { return nil } }.joined() }

    /// V04d: the call text a local step generated reaches the history through the router; a remote step has none.
    func testRouterForwardsTheLocalCallTextOnlyForALocalStep() async throws {
        let call = ToolCall(id: "c1", name: "look")
        local.calls = [call]; local.reply = []; local.lastToolCallText = "<tool_call>look</tool_call>"
        remote.script = [.hang]
        let r = router(budget: 0.25)
        let ev = try await collect(r)
        XCTAssertTrue(ev.contains(.toolCalls([call])))
        XCTAssertEqual(r.lastToolCallText, "<tool_call>look</tool_call>", "the local model's own text")
        remote.script = [.calls([call]), .end]
        let remoteRouter = router(budget: 1)
        _ = try await collect(remoteRouter)
        XCTAssertNil(remoteRouter.lastToolCallText, "a remote step has no generated markup")
    }

    func testLocalOnlyNeverBuildsTheRemote() async throws {
        mode = .localOnly
        let r = router()
        let ev = try await collect(r)
        XCTAssertEqual(text(ev), "Local answer.")
        XCTAssertEqual(remoteBuilt, 0)
        XCTAssertNil(r.remoteIfBuilt)
        r.prewarm()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(remoteBuilt, 0, "pre-warm is a network request: never in localOnly")
    }

    func testRemoteWinsCancelsHedgeAndStaysOk() async throws {
        remote.script = [.wait(150), .tok("Remote "), .tok("hello."), .end]
        let r = router(budget: 1)
        let ev = try await collect(r)
        XCTAssertEqual(text(ev), "Remote hello.")
        XCTAssertEqual(r.lastRoute, "remote")
        XCTAssertEqual(local.fresh, 0)
        XCTAssertEqual(local.warms.count, 1, "hedge started at 0.1 s")
        XCTAssertGreaterThanOrEqual(local.warmCancels, 1, "remote won: the hedge prefill is cancelled")
        XCTAssertEqual(statuses.last, "ok:")
    }

    func testSlowFirstTokenFallsBackToLocalAndCancelsRemote() async throws {
        remote.script = [.hang]
        let r = router(budget: 0.25)
        let ev = try await collect(r)
        XCTAssertEqual(text(ev), "Local answer.")
        XCTAssertEqual(remote.cancelled, 1)
        XCTAssertEqual(r.lastRoute, "local(fallback)")
        XCTAssertEqual(r.lastFallbackReason, "timeout")
        XCTAssertFalse(ev.contains(.reset(.restart)), "nothing was emitted, so there is nothing to reset")
        XCTAssertTrue(ev.contains(.routeChanged(to: "local")))
        XCTAssertEqual(statuses.last, "fallback:timeout (retrying)", "cold path: not counted, warm-up retried")
    }

    func testHttp4xxBeforeContentFallsBackAndFlagsConfigError() async throws {
        remote.script = [.fail(RemoteError.unauthorized("bad key"))]
        let r = router()
        let ev = try await collect(r)
        XCTAssertEqual(text(ev), "Local answer.")
        XCTAssertEqual(r.lastFallbackReason, "http4xx")
        XCTAssertTrue(statuses.last?.hasPrefix("fallback:config error") ?? false, "\(statuses)")
    }

    func testReasoningOnlyRemoteIsGivenTheLongerBudgetThenFallsBack() async throws {
        remote.script = [.reasoning, .wait(100), .reasoning, .hang]
        let r = router(budget: 0.15)
        let t0 = Date()
        let ev = try await collect(r)
        let took = Date().timeIntervalSince(t0)
        XCTAssertEqual(text(ev), "Local answer.")
        XCTAssertEqual(r.lastFallbackReason, "reasoning_budget")
        XCTAssertGreaterThan(took, 0.45, "reasoning moved the budget from 0.15 s to 0.5 s")
        XCTAssertTrue(statuses.contains("thinking:remote thinking"))
        XCTAssertTrue(ev.contains(.reasoning))
    }

    func testReasoningOnlyStreamThatEndsStillWaitsForTheReasoningBudget() async throws {
        remote.script = [.reasoning, .reasoning, .end]
        let r = router(budget: 0.15)
        let t0 = Date()
        let ev = try await collect(r)
        XCTAssertEqual(text(ev), "Local answer.")
        XCTAssertEqual(r.lastFallbackReason, "reasoning_budget")
        XCTAssertGreaterThan(Date().timeIntervalSince(t0), 0.45)
    }

    func testTruncatedMidReplyAfterAudioBegunContinuesLocallyWithPrefix() async throws {
        remote.script = [.tok("Hello there. "), .tok("How are yo"), .fail(RemoteError.truncated)]
        begun = 1
        let r = router(budget: 1)
        let ev = try await collect(r)
        XCTAssertEqual(local.continuations, ["Hello there. How are "])
        XCTAssertEqual(local.fresh, 0)
        let kinds = ev.compactMap { e -> String? in
            switch e { case .reset(.continue): return "continue"; case .reset(.restart): return "restart"; default: return nil } }
        XCTAssertEqual(kinds, ["continue"])
        XCTAssertEqual(text(ev), "Hello there. How are yo" + "Local answer.", "the local continuation is appended, the prefix is not re-emitted")
        XCTAssertEqual(r.lastFallbackReason, "truncated")
    }

    func testMidReplyFailureBeforeAnyAudioRestartsTheReply() async throws {
        remote.script = [.tok("Hello "), .fail(RemoteError.network("reset"))]
        begun = 0
        let ev = try await collect(router(budget: 1))
        XCTAssertTrue(ev.contains(.reset(.restart)))
        XCTAssertEqual(local.fresh, 1)
        XCTAssertTrue(local.continuations.isEmpty)
    }

    func testUnsupportedContinuationRestartsInstead() async throws {
        remote.script = [.tok("Hello there. How "), .fail(RemoteError.truncated)]
        begun = 1
        local.continuationThrows = true
        let ev = try await collect(router(budget: 1))
        XCTAssertTrue(ev.contains(.reset(.continue)))
        XCTAssertTrue(ev.contains(.reset(.restart)), "no template room for the prefix: start over")
        XCTAssertEqual(local.fresh, 1)
    }

    func testStallPrefillsThenSwitchesWhenConfirmed() async throws {
        remote.script = [.tok("Hello there. How are yo"), .hang]
        begun = 1
        let r = router(budget: 1)
        let task = Task { try await self.collect(r) }
        try await Task.sleep(for: .milliseconds(150))
        remote.onStall?(.suspected)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(local.warms.last ?? nil, "Hello there. How are ", "continuation prefill starts at the suspected stall")
        remote.onStall?(.confirmed)
        let ev = try await task.value
        XCTAssertEqual(local.continuations, ["Hello there. How are "])
        XCTAssertTrue(ev.contains(.reset(.continue)))
        XCTAssertEqual(r.lastFallbackReason, "midstream")
    }

    func testStallRecoveredCancelsPrefillAndKeepsRemote() async throws {
        remote.script = [.tok("One. "), .wait(300), .tok("Two."), .end]
        begun = 1
        let r = router(budget: 1)
        let task = Task { try await self.collect(r) }
        try await Task.sleep(for: .milliseconds(100))
        remote.onStall?(.suspected)
        try await Task.sleep(for: .milliseconds(50))
        remote.onStall?(.recovered)
        let ev = try await task.value
        XCTAssertEqual(text(ev), "One. Two.")
        XCTAssertEqual(local.fresh + local.continuations.count, 0)
        XCTAssertGreaterThanOrEqual(local.warmCancels, 1)
    }

    func testStallSwitchesEarlyWhenQueuedAudioDrains() async throws {
        remote.script = [.tok("One. Two"), .hang]
        begun = 1
        let r = router(budget: 1)
        let task = Task { try await self.collect(r) }
        try await Task.sleep(for: .milliseconds(100))
        remote.onStall?(.suspected)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(local.continuations.count, 0, "audio still queued: wait for the confirmation")
        drained = true
        let ev = try await task.value
        XCTAssertEqual(local.continuations.count, 1)
        XCTAssertTrue(ev.contains(.reset(.continue)))
    }

    func testRemoteOnlySurfacesTheErrorWithoutFallback() async throws {
        mode = .remoteOnly
        remote.script = [.fail(RemoteError.http(status: 500, detail: "boom"))]
        let r = router()
        do { _ = try await collect(r); XCTFail("must throw") } catch { XCTAssertEqual((error as? RemoteError)?.reason, "http5xx") }
        XCTAssertEqual(local.fresh, 0)
        XCTAssertEqual(statuses.last?.hasPrefix("unavailable:"), true)
    }

    func testBreakerOpensAfterTwoWarmFailuresAndCancelAloneNeverCounts() async throws {
        let r = router(budget: 1)
        r.noteWarm()
        remote.script = [.fail(RemoteError.http(status: 503, detail: ""))]
        _ = try await collect(r)
        XCTAssertFalse(r.breakerOpen)
        _ = try await collect(r)
        XCTAssertTrue(r.breakerOpen, "two consecutive failures after warm skip the remote")
        remote.requests = 0
        let ev = try await collect(r)
        XCTAssertEqual(remote.requests, 0, "no 2.5 s penalty while the breaker is open")
        XCTAssertEqual(text(ev), "Local answer.")
        r.resetBreaker()
        XCTAssertFalse(r.breakerOpen, "a successful Test connection resets it")
    }

    func testColdFailureIsNotCountedAndBargeInCancelIsNeverAFailure() async throws {
        var c = FallbackCoordinator()
        let t = Date()
        XCTAssertEqual(c.recordFailure(reason: "timeout", midstream: false, requestStart: t, lastCancel: nil, now: t), .coldRetryWarm)
        XCTAssertEqual(c.consecutiveFailures, 0)
        XCTAssertEqual(c.recordFailure(reason: "timeout", midstream: false, requestStart: t, lastCancel: t.addingTimeInterval(-2), now: t), .slotHeld)
        c.markWarm(t)
        XCTAssertEqual(c.recordFailure(reason: "timeout", midstream: false, requestStart: t, lastCancel: nil, now: t), .counted(consecutive: 1))
        XCTAssertEqual(c.recordFailure(reason: "http5xx", midstream: false, requestStart: t, lastCancel: nil, now: t), .opened)
        XCTAssertTrue(c.isOpen(t.addingTimeInterval(29)))
        XCTAssertFalse(c.isOpen(t.addingTimeInterval(31)))
        // The router: cancelling a turn never reports a failure.
        remote.script = [.hang]
        let r = router(budget: 5)
        let s = r.streamResponse(messages: [ChatMessage(role: .user, content: "x")], params: .voiceDefault)
        let task = Task { for try await _ in s {} }
        try await Task.sleep(for: .milliseconds(80))
        r.cancel()
        _ = await task.result
        XCTAssertEqual(r.coordinator.consecutiveFailures, 0)
        XCTAssertGreaterThanOrEqual(remote.cancelled, 1)
        XCTAssertGreaterThanOrEqual(local.warmCancels, 1)
    }

    // R3-15: the server may still hold its single slot for the request the user just cancelled.
    func testFirstContentTimeoutRightAfterACancelDoesNotTripTheBreaker() async throws {
        remote.script = [.hang]
        let r = router(budget: 0.15)
        r.noteWarm()
        let first = r.streamResponse(messages: [ChatMessage(role: .user, content: "x")], params: .voiceDefault)
        let t = Task { for try await _ in first {} }
        try await Task.sleep(for: .milliseconds(60))
        r.cancel()
        _ = await t.result
        for _ in 0..<3 { _ = try await collect(r) }   // each times out at 0.15 s, all within the 5 s grace
        XCTAssertEqual(r.coordinator.consecutiveFailures, 0)
        XCTAssertFalse(r.breakerOpen)
    }

    // The pipeline owns what has played and the clean prefix: no word is lost or repeated across the switch.
    func testPipelineContinuationSpeaksEveryWordExactlyOnce() async throws {
        let speaker = FakeSpeaker()
        let p = VoicePipeline()
        p.speechOverride = speaker
        remote.script = [.tok("[mood:happy:2]Hello there. "), .tok("How ar"), .wait(250), .fail(RemoteError.truncated)]
        local.reply = ["are you today? ", "Fine."]   // the cut word "ar" is re-produced whole
        let r = router(budget: 2)
        r.hooks = p.makeRouteHooks()
        p.llmManager.backendOverride = r
        var spoken: [String] = []
        p.segmentObserver = { spoken.append($0) }
        p.debugInjectUtterance("hi")
        try await Task.sleep(for: .milliseconds(200))
        let end = Date().addingTimeInterval(10)
        while Date() < end, !(p.state == .listening || p.state == .idle) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(local.continuations, ["[mood:happy:2]Hello there. How "], "prefix = tags + clean text cut at the last complete word")
        XCTAssertEqual(p.continueCount, 1)
        XCTAssertEqual(spoken, ["Hello there.", "How are you today?", "Fine."], "every word exactly once: \(spoken)")
        XCTAssertEqual(p.conversationHistory.last?.text, "Hello there. How are you today? Fine.")
    }
}
