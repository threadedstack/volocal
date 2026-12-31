import Foundation

private let logger = VLog.logger("route")

/// What the router needs from the on-device backend (`LocalLlamaProvider`; tests inject a fake).
@MainActor
protocol RoutableLocal: LLMBackend {
    /// The hedge prefill can run (prefix reuse works for this architecture; recurrent models cannot isolate it).
    var supportsHedge: Bool { get }
    /// Continues the SAME reply from `prefix` (clean text + accepted mood tags). Throws
    /// `LocalLlamaProvider.ContinuationError.unsupported` before any token when the template cannot place it.
    func streamContinuation(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String) -> AsyncThrowingStream<LLMEvent, Error>
    /// Prefill only (no decode); a later stream of the same prompt reuses it.
    func warm(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String?)
    func cancelWarm()
    func finishWarm() async
}

/// What the router needs from the remote backend (`RemoteOpenAIProvider`).
@MainActor
protocol RoutableRemote: LLMBackend {
    var onStall: ((RemoteStall) -> Void)? { get set }
    /// Cheap reachability request that wakes a cold tailnet path. True when the server answered.
    func prewarm() async -> Bool
}

/// The pipeline's side of a route switch (decision 8 + R3-12): playback-begun tracking and the clean-text prefix
/// live in the PIPELINE, so the router asks. The pipeline consumes the stream asynchronously, so `settle(n)` first
/// waits until it applied the `n` events the router has emitted so far.
struct RouteHooks {
    var settle: (Int) async -> Void
    /// Segments whose first audio buffer was scheduled this turn (decision 2).
    var segmentsBegun: () -> Int
    /// The prefix a continuation would use (post-parser clean text + accepted tags, cut at the last complete word).
    /// Does not change anything.
    var peekPrefix: () -> String
    /// Same, and trims the unfinished word out of the pipeline's buffers so every word reaches TTS exactly once.
    var commitPrefix: () -> String
    /// Nothing is queued behind the segment that is playing.
    var audioNearlyDrained: () -> Bool
}

/// Chooses the backend by `LLMMode` (R02): `.localOnly` never touches the network (the remote provider is not even
/// constructed); `.remotePreferredWithLocalFallback` races the remote against a first-content budget, hedges with a
/// local prefill, and falls back to the local model before or in the middle of a reply; `.remoteOnly` and `.perception` surface errors.
@MainActor
final class LLMRouter: LLMBackend {
    nonisolated var backendID: String { "router" }

    // Collaborators (closures so tests control every one of them).
    private let local: RoutableLocal
    private let makeRemote: () -> RoutableRemote
    private let mode: () -> LLMMode
    /// Time to the first non-empty content token before the remote is abandoned.
    var firstContentBudget: () -> TimeInterval
    var hooks: RouteHooks?
    /// Awaited before the router warms the local model for a hedged remote turn (4.5): the idle scheduler stops its running job and returns
    /// once it has, so the warm-up and a background job are never on the context together.
    var beforeLocalWarm: (() async -> Void)?
    var setStatus: (RouteStatus.Kind, String) -> Void = { RouteStatus.shared.set($0, detail: $1) }
    var now: () -> Date = Date.init

    /// Budget once the remote proves it is reasoning (`.reasoning` events): the thinking models are slower.
    var reasoningBudget: TimeInterval = 8
    /// The local prefill hedge starts this long after the request, when no content has arrived yet.
    var hedgeDelay: TimeInterval = 1.0

    private(set) var remoteIfBuilt: RoutableRemote?
    fileprivate(set) var coordinator = FallbackCoordinator()
    /// `"remote"`, `"local"`, `"local(fallback)"` or `"remote(error)"`: the route of the last turn.
    fileprivate(set) var lastRoute = "local"
    fileprivate(set) var lastFallbackReason: String?
    fileprivate(set) var fallbackCount = 0
    private(set) var lastCancelAt: Date?
    private var activeTask: Task<Void, Never>?
    private var runSeq = 0
    private var lastPrewarmAt: Date?

    init(local: RoutableLocal, makeRemote: @escaping () -> RoutableRemote, mode: @escaping () -> LLMMode,
         firstContentBudget: @escaping () -> TimeInterval) {
        self.local = local
        self.makeRemote = makeRemote
        self.mode = mode
        self.firstContentBudget = firstContentBudget
    }

    var isReady: Bool {
        switch mode() {
        case .localOnly: return local.isReady
        case .remoteOnly, .perception: return remoteInstance().isReady
        case .remotePreferredWithLocalFallback: return local.isReady || remoteInstance().isReady
        }
    }

    fileprivate func remoteInstance() -> RoutableRemote {
        if let r = remoteIfBuilt { return r }
        let r = makeRemote()
        remoteIfBuilt = r
        return r
    }

    /// Breaker facts for the harness and the chip.
    var breakerOpen: Bool { coordinator.isOpen(now()) }
    /// The remote just answered (pre-warm, test connection): the path is warm.
    func noteWarm() { coordinator.markWarm(now()) }
    func resetRouteHistory() {
        coordinator = FallbackCoordinator()
        lastCancelAt = nil
        lastPrewarmAt = nil
    }
    func resetBreaker() {
        coordinator.reset()
        logger.info("[route] breaker reset")
    }

    // MARK: Pre-warm

    /// The first STT partial of an utterance arrived: wake the remote path before the transcript is final.
    func prewarm() {
        guard mode() != .localOnly, !breakerOpen else { return }
        if let t = lastPrewarmAt, now().timeIntervalSince(t) < 10 { return }
        lastPrewarmAt = now()
        let remote = remoteInstance()
        Task { @MainActor [weak self] in
            let ok = await remote.prewarm()
            guard let self else { return }
            if ok { self.noteWarm() }
            logger.info("[route] prewarm ok=\(ok)")
        }
    }

    /// One warm-up retry after a cold-path failure (the first failure is a wake-up, not a ban).
    fileprivate func retryWarm() {
        let remote = remoteInstance()
        Task { @MainActor [weak self] in
            let ok = await remote.prewarm()
            guard let self else { return }
            if ok {
                self.coordinator.markWarm(self.now())
                logger.info("[route] retry-warm ok=true")
            } else {
                let v = self.coordinator.recordWarmFailure(now: self.now())
                logger.info("[route] retry-warm ok=false verdict=\(v)")
                if v == .opened { self.noteBreakerOpen() }
            }
        }
    }

    fileprivate func noteBreakerOpen() {
        logger.info("[route] breaker open skip_s=\(Int(FallbackCoordinator.skipSeconds))")
        setStatus(.fallback, "remote skipped for \(Int(FallbackCoordinator.skipSeconds)) s")
    }

    // MARK: LLMBackend

    /// Whether the last tool step came from the on-device model (its generated call text is kept) or from the remote one.
    fileprivate var stepFromLocal = false
    var lastToolCallText: String? { stepFromLocal ? local.lastToolCallText : nil }

    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        supersede()
        runSeq += 1
        let m = mode()
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self else { continuation.finish(); return }
                do {
                    switch m {
                    case .localOnly: try await self.runLocalOnly(messages: messages, params: params, tools: tools, continuation: continuation)
                    case .remoteOnly, .perception: try await self.runRemoteOnly(messages: messages, params: params, tools: tools, continuation: continuation)
                    case .remotePreferredWithLocalFallback:
                        let run = RouteRun(router: self, messages: messages, params: params, tools: tools, out: continuation)
                        try await run.execute()
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            activeTask = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Aborts the reply in flight (barge-in, tap, resign). Never a breaker failure.
    func cancel() {
        if activeTask != nil, mode() != .localOnly { lastCancelAt = now() }
        supersede()
        remoteIfBuilt?.cancel()
        local.cancelWarm()
        local.cancel()
    }

    private func supersede() {
        activeTask?.cancel()
        activeTask = nil
        remoteIfBuilt?.onStall = nil
    }

    // MARK: Modes without a race

    private func runLocalOnly(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec],
                              continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation) async throws {
        logger.info("[route] mode=localOnly try=local")
        lastRoute = "local"
        setStatus(.ok, "")
        for try await e in local.streamResponse(messages: messages, params: params, tools: tools) {
            if case .toolCalls = e { stepFromLocal = true }
            continuation.yield(e)
        }
    }

    private func runRemoteOnly(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec],
                               continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation) async throws {
        let remote = remoteInstance()
        logger.info("[route] mode=remoteOnly try=remote")
        lastRoute = "remote"
        continuation.yield(.routeChanged(to: "remote"))
        var gotContent = false
        do {
            for try await e in remote.streamResponse(messages: messages, params: params, tools: tools) {
                switch e {
                case .reasoning: if !gotContent { setStatus(.thinking, "remote thinking") }
                case .token(let t) where !t.isEmpty && !gotContent: gotContent = true; setStatus(.ok, "")
                // A step with calls is a normal reply: its first delta is the first content.
                case .toolCalls where !gotContent, .toolCallStarted where !gotContent: gotContent = true; setStatus(.ok, "")
                default: break
                }
                if case .toolCalls = e { stepFromLocal = false }
                continuation.yield(e)
            }
            if !Task.isCancelled { coordinator.recordSuccess(now()); setStatus(.ok, "") }
        } catch {
            guard !Task.isCancelled else { return }
            let reason = (error as? RemoteError)?.reason ?? "error"
            lastRoute = "remote(error)"
            logger.info("[route] remoteOnly error reason=\(reason)")
            setStatus(.unavailable, reason == "http4xx" ? "config error: \(error.localizedDescription)" : error.localizedDescription)
            throw error
        }
    }

    // MARK: Used by RouteRun

    fileprivate var localBackend: RoutableLocal { local }
    fileprivate var routeHooks: RouteHooks? { hooks }
    fileprivate func markStep(fromLocal: Bool) { stepFromLocal = fromLocal }
}

/// One `.remotePreferredWithLocalFallback` turn: a serial state machine over timer, stall and stream signals.
private enum Sig {
    case remote(Int, LLMEvent), remoteEnd(Int), remoteFail(Int, Error)
    case local(Int, LLMEvent), localEnd(Int), localFail(Int, Error)
    case budget(Int), hedge, stall(RemoteStall), tick
}

@MainActor
private final class RouteRun {
    unowned let r: LLMRouter
    let messages: [ChatMessage]
    let params: SamplingParams
    let tools: [ToolSpec]
    let out: AsyncThrowingStream<LLMEvent, Error>.Continuation
    let sigs: AsyncStream<Sig>
    let sc: AsyncStream<Sig>.Continuation
    let t0: Date

    var emitted = 0
    var gotContent = false
    var reasoningSeen = false
    var suspected = false
    var onLocal = false
    var remote: RoutableRemote?
    var remoteGen = 0, localGen = 0, budgetGen = 0
    var budgetTask: Task<Void, Never>?
    var hedgeTask: Task<Void, Never>?
    var tickTask: Task<Void, Never>?
    var remotePump: Task<Void, Never>?
    var localPump: Task<Void, Never>?

    init(router: LLMRouter, messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], out: AsyncThrowingStream<LLMEvent, Error>.Continuation) {
        r = router
        self.messages = messages
        self.params = params
        self.tools = tools
        self.out = out
        let made = AsyncStream.makeStream(of: Sig.self)
        sigs = made.stream
        sc = made.continuation
        t0 = router.now()
    }

    private var local: RoutableLocal { r.localBackend }
    private func ms() -> Int { Int(r.now().timeIntervalSince(t0) * 1000) }

    private func send(_ e: LLMEvent) {
        emitted += 1
        out.yield(e)
    }

    private func teardown() {
        budgetTask?.cancel(); hedgeTask?.cancel(); tickTask?.cancel()
        remotePump?.cancel(); localPump?.cancel()
        remote?.onStall = nil
        sc.finish()
    }

    func execute() async throws {
        defer { teardown() }
        let now = r.now()
        if r.coordinator.isOpen(now) {
            let rem = Int(r.coordinator.remaining(now).rounded(.up))
            logger.info("[route] mode=remotePreferred try=local reason=breaker remaining_s=\(rem)")
            r.setStatus(.fallback, "remote skipped (\(rem) s)")
            r.lastRoute = "local(fallback)"
            onLocal = true
            await startLocalFresh()
        } else {
            let remote = r.remoteInstance()
            self.remote = remote
            guard remote.isReady else {
                logger.info("[route] fallback reason=config after_ms=0 phase=first")
                r.setStatus(.fallback, "remote not configured")
                r.lastRoute = "local(fallback)"
                r.fallbackCount += 1
                r.lastFallbackReason = "config"
                send(.routeChanged(to: "local"))
                onLocal = true
                await startLocalFresh()
                return try await loop()
            }
            logger.info("[route] mode=remotePreferred try=remote")
            r.lastRoute = "remote"
            send(.routeChanged(to: "remote"))
            remote.onStall = { [sc] s in sc.yield(.stall(s)) }
            startRemote()
            scheduleBudget(max(0.05, r.firstContentBudget()))
            let hedge = r.hedgeDelay
            hedgeTask = Task { @MainActor [sc] in
                try? await Task.sleep(for: .seconds(hedge))
                if !Task.isCancelled { sc.yield(.hedge) }
            }
        }
        try await loop()
    }

    private func loop() async throws {
        for await sig in sigs {
            if Task.isCancelled { return }
            if try await handle(sig) { return }
        }
    }

    // MARK: Starting streams

    private func startRemote() {
        guard let remote else { return }
        remoteGen += 1
        let g = remoteGen
        let stream = remote.streamResponse(messages: messages, params: params, tools: tools)
        remotePump = Task { @MainActor [sc] in
            do {
                for try await e in stream { sc.yield(.remote(g, e)) }
                sc.yield(.remoteEnd(g))
            } catch { sc.yield(.remoteFail(g, error)) }
        }
    }

    private func pumpLocal(_ stream: AsyncThrowingStream<LLMEvent, Error>) {
        localGen += 1
        let g = localGen
        localPump = Task { @MainActor [sc] in
            do {
                for try await e in stream { sc.yield(.local(g, e)) }
                sc.yield(.localEnd(g))
            } catch { sc.yield(.localFail(g, error)) }
        }
    }

    private func startLocalFresh() async {
        await local.finishWarm()   // a hedge prefill in flight is reused, not aborted
        pumpLocal(local.streamResponse(messages: messages, params: params, tools: tools))
    }

    private func scheduleBudget(_ seconds: TimeInterval) {
        budgetTask?.cancel()
        budgetGen += 1
        let g = budgetGen
        budgetTask = Task { @MainActor [sc] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { sc.yield(.budget(g)) }
        }
    }

    // MARK: Signals

    /// Returns true when the turn is complete.
    private func handle(_ sig: Sig) async throws -> Bool {
        switch sig {
        case .remote(let g, let ev):
            guard g == remoteGen, !onLocal else { return false }
            switch ev {
            case .reasoning:
                if !gotContent, !reasoningSeen {
                    reasoningSeen = true
                    r.setStatus(.thinking, "remote thinking")
                    logger.info("[route] remote thinking after_ms=\(ms()) budget_s=\(r.reasoningBudget)")
                    scheduleBudget(r.reasoningBudget)
                }
                send(.reasoning)
            case .toolCalls, .toolCallStarted:
                // A step with calls is a complete reply, not an empty one: its first delta counts as the first content
                // (a long call stream must not run into the first-content budget).
                if !gotContent {
                    gotContent = true
                    budgetTask?.cancel(); hedgeTask?.cancel()
                    local.cancelWarm()
                    r.setStatus(.ok, "")
                    logger.info("[route] remote tool calls ms=\(ms())")
                }
                send(ev)
            case .token(let t):
                if t.isEmpty { return false }
                if !gotContent {
                    gotContent = true
                    budgetTask?.cancel(); hedgeTask?.cancel()
                    local.cancelWarm()
                    r.setStatus(.ok, "")
                    logger.info("[route] remote first content ms=\(ms())")
                }
                if case .toolCalls = ev { r.markStep(fromLocal: false) }
                send(ev)
            default:
                send(ev)
            }
            return false

        case .remoteEnd(let g):
            guard g == remoteGen, !onLocal else { return false }
            // Reasoning without an answer is still "thinking" as far as the budget goes: the reasoning budget (already
            // scheduled at the first reasoning delta) decides, whether the stream stayed open or ended.
            if !gotContent, reasoningSeen { logger.info("[route] remote ended with reasoning only after_ms=\(ms()); waiting for the reasoning budget"); return false }
            guard gotContent else { await failover(reason: "empty", detail: "the remote reply was empty"); return false }
            r.coordinator.recordSuccess(r.now())
            r.setStatus(.ok, "")
            r.lastRoute = "remote"
            logger.info("[route] done route=remote ms=\(ms())")
            return true

        case .remoteFail(let g, let e):
            guard g == remoteGen, !onLocal else { return false }
            let reason = (e as? RemoteError)?.reason ?? "network"
            await failover(reason: reason, detail: e.localizedDescription)
            return false

        case .budget(let g):
            guard g == budgetGen, !gotContent, !onLocal else { return false }
            await failover(reason: reasoningSeen ? "reasoning_budget" : "timeout", detail: reasoningSeen ? "the remote model kept reasoning" : "no first token in time")
            return false

        case .hedge:
            guard !gotContent, !onLocal, local.supportsHedge else { return false }
            await r.beforeLocalWarm?()
            local.warm(messages: messages, params: params, tools: tools, prefix: nil)
            logger.info("[route] hedge prefill started after_ms=\(ms())")
            return false

        case .stall(let s):
            guard gotContent, !onLocal else { return false }
            switch s {
            case .suspected:
                suspected = true
                await r.routeHooks?.settle(emitted)
                let prefix = r.routeHooks?.peekPrefix() ?? ""
                logger.info("[route] stall suspected after_ms=\(ms()) prefix_chars=\(prefix.count)")
                if local.supportsHedge, !prefix.isEmpty { await r.beforeLocalWarm?(); local.warm(messages: messages, params: params, tools: tools, prefix: prefix) }
                tickTask?.cancel()
                tickTask = Task { @MainActor [sc] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        if !Task.isCancelled { sc.yield(.tick) }
                    }
                }
            case .recovered:
                suspected = false
                tickTask?.cancel()
                local.cancelWarm()
                logger.info("[route] stall recovered")
            case .confirmed:
                await failover(reason: "midstream", detail: "the remote stream stalled")
            }
            return false

        case .tick:
            if suspected, !onLocal, r.routeHooks?.audioNearlyDrained() ?? true {
                await failover(reason: "midstream", detail: "the remote stream stalled")
            }
            return false

        case .local(let g, let ev):
            guard g == localGen, onLocal else { return false }
            if case .toolCalls = ev { r.markStep(fromLocal: true) }
            send(ev)
            return false

        case .localEnd(let g):
            guard g == localGen, onLocal else { return false }
            logger.info("[route] done route=local ms=\(ms())")
            return true

        case .localFail(let g, let e):
            guard g == localGen, onLocal else { return false }
            if e is LocalLlamaProvider.ContinuationError {
                // The template cannot place a prefix: start the reply over instead (nothing local was emitted).
                logger.info("[route] local-continue unsupported: restarting reply")
                send(.reset(.restart))
                await startLocalFresh()
                return false
            }
            throw e
        }
    }

    // MARK: Failover

    private func failover(reason: String, detail: String) async {
        guard !onLocal else { return }
        onLocal = true
        remoteGen += 1
        remote?.cancel()
        remote?.onStall = nil
        remotePump?.cancel()
        budgetTask?.cancel(); hedgeTask?.cancel(); tickTask?.cancel()
        let midstream = gotContent
        let after = ms()
        r.fallbackCount += 1
        r.lastFallbackReason = reason
        r.lastRoute = "local(fallback)"
        logger.info("[route] fallback reason=\(reason) after_ms=\(after) phase=\(midstream ? "midstream" : "first")")

        switch r.coordinator.recordFailure(reason: reason, midstream: midstream, requestStart: t0, lastCancel: r.lastCancelAt, now: r.now()) {
        case .opened:
            r.noteBreakerOpen()
        case .coldRetryWarm:
            logger.info("[route] cold path: not counted, retrying warm-up")
            r.setStatus(.fallback, "\(reason) (retrying)")
            r.retryWarm()
        case .slotHeld:
            logger.info("[route] not counted: previous request cancelled <\(Int(FallbackCoordinator.cancelGrace)) s ago")
            r.setStatus(.fallback, reason)
        case .counted:
            r.setStatus(.fallback, reason == "http4xx" ? "config error: \(detail)" : reason)
        }
        if reason == "http4xx" { r.setStatus(.fallback, "config error: \(detail)") }

        guard midstream else {
            send(.routeChanged(to: "local"))
            await startLocalFresh()
            return
        }

        // Mid-reply: the pipeline decides what is already out (decision 2): nothing begun -> start over; else continue.
        await r.routeHooks?.settle(emitted)
        await local.finishWarm()
        await r.routeHooks?.settle(emitted)
        let begun = r.routeHooks?.segmentsBegun() ?? 0
        if begun == 0 {
            logger.info("[route] restart: nothing played yet")
            send(.reset(.restart))
            send(.routeChanged(to: "local"))
            await startLocalFresh()
            return
        }
        let prefix = r.routeHooks?.commitPrefix() ?? ""
        guard !prefix.isEmpty else {
            send(.reset(.restart))
            send(.routeChanged(to: "local"))
            await startLocalFresh()
            return
        }
        logger.info("[route] local-continue prefix_chars=\(prefix.count)")
        send(.reset(.continue))
        send(.routeChanged(to: "local"))
        pumpLocal(local.streamContinuation(messages: messages, params: params, tools: tools, prefix: prefix))
    }
}
