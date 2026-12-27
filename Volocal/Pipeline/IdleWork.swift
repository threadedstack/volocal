import Foundation
import os

private let logger = VLog.logger("idle")

extension Notification.Name {
    /// The chat model was loaded or unloaded (a context size change is a reload), or the persona was applied.
    static let conversationSetupChanged = Notification.Name("volocal.conversationSetupChanged")
}

/// Stop request for the running idle job. The job checks `requested` at every boundary of its work.
final class IdleStop: @unchecked Sendable {
    // Plain stored properties under a lock: a closure kept inside a generic lock's state is wrapped once more on
    // every access, and releasing that chain after a long run overflows the stack.
    private let lock = NSLock()
    private var isRequested = false
    private var handler: (@Sendable () -> Void)?

    var requested: Bool { lock.withLock { isRequested } }

    /// Runs `handler` when the stop is requested (at once when it already was): for work that can be cut inside a step.
    func onRequest(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let fire = isRequested
        if !fire { self.handler = handler }
        lock.unlock()
        if fire { handler() }
    }

    func request() {
        lock.lock()
        let handler = isRequested ? nil : self.handler
        isRequested = true
        self.handler = nil
        lock.unlock()
        handler?()
    }
}

/// One kind of background work that runs in the breaks of the conversation (context plan 4.5).
@MainActor
protocol IdleJob: AnyObject {
    var name: String { get }
    /// Lower runs first: prewarm 10, compaction read 20, notes 30, embedding 40, day and period summaries 50.
    var order: Int { get }
    func hasWork() async -> Bool
    /// Works until nothing is left or `stop` is requested, keeping what it finished. Returns false when it could
    /// not do anything right now (it is then left alone until the next poke).
    func run(stop: IdleStop) async -> Bool
    /// Reset, or a model, persona or context change: partial work that no longer applies is dropped.
    func discardProgress()
    /// True for a job that is served between the chunks of a running job of a higher order number, because what it does is a load the
    /// conversation asked for (the search model for a search), not a share of a backlog.
    var preemptsRunningJob: Bool { get }
    /// The job decodes with the chat model (prewarm, compaction read, notes, summaries). The search-model jobs do not.
    var usesChatModel: Bool { get }
}
extension IdleJob { var usesChatModel: Bool { false } }

extension IdleJob { var preemptsRunningJob: Bool { false } }

/// What the scheduler looks at. All of it is read on the main actor when it evaluates.
struct IdleSignals: Equatable {
    var appActive = true
    var llmGenerating = false
    /// TTS still has text to synthesise. Playback of audio already synthesised does not count.
    var ttsSynthesising = false
    var turnInProgress = false
    /// The user is speaking while nothing is playing.
    var userSpeaking = false
    /// A chat model is being loaded: its memory is measured and fitted without the search model beside it.
    var modelLoading = false
    var lowPower = false
    /// Continuous camera frames are being pre-decoded into the chat model (V05): the model is that work's, so no job that decodes
    /// with it starts or keeps running; the search-model jobs are not affected.
    var cameraPreDecode = false

    /// A break (plan 4.5): the app is active, the LLM is not generating, TTS has finished synthesising and no turn
    /// is in progress.
    var isBreak: Bool { appActive && !llmGenerating && !ttsSynthesising && !turnInProgress && !userSpeaking && !modelLoading }
    /// Low Power Mode: the running job pauses, nothing new starts.
    var isPaused: Bool { lowPower }

    var blocker: String? {
        if !appActive { return "inactive" }
        if turnInProgress { return "turn" }
        if llmGenerating { return "generating" }
        if ttsSynthesising { return "synthesising" }
        if userSpeaking { return "speech" }
        if modelLoading { return "model-load" }
        if lowPower { return "low-power" }
        return nil
    }
}

/// `b` of the step arithmetic (4.4): the measured break time per exchange of this conversation, the mean idle time between a reply
/// becoming final and the next utterance being accepted, after the jobs that run before the build read (the prewarm).
struct BreakMeter: Equatable, Sendable {
    private(set) var count = 0
    private var total = 0.0
    private var finalAt: Double?
    private var busy = 0.0

    /// The mean break, nil until the first exchange has been followed by an utterance.
    var mean: Double? { count > 0 ? total / Double(count) : nil }
    /// A reply became final at `t` (seconds on one clock).
    mutating func replyFinal(at t: Double) { finalAt = t; busy = 0 }
    /// A job that runs before the build read used `seconds` of the open break.
    mutating func higherPriorityJob(seconds: Double) { if finalAt != nil { busy += max(0, seconds) } }
    /// The next utterance was accepted at `t`: the break is over and counted.
    mutating func utteranceAccepted(at t: Double) {
        guard let f = finalAt else { return }
        total += max(0, t - f - busy)
        count += 1
        finalAt = nil; busy = 0
    }
    /// Reset chat starts a new conversation: the measurement starts over.
    mutating func reset() { self = BreakMeter() }
}

/// Runs background jobs in the breaks of the conversation, one at a time, and gets out of the way the moment the
/// conversation needs the phone (context plan 4.5).
@MainActor
final class IdleWork {
    /// Jobs that run before the compaction read (order below this) take their time out of the break `b` measures.
    nonisolated static let buildReadOrder = 20
    /// The day and period summaries run last (4.5 order: prewarm 10, compaction read 20, notes 30, embedding 40, summaries 50).
    nonisolated static let rollupOrder = 50
    /// The measured break time per exchange (4.4).
    private(set) var breaks = BreakMeter()
    nonisolated static func clock() -> Double { ProcessInfo.processInfo.systemUptime }
    /// A reply became final: played to its end, or cut by a barge-in or a tap (the break begins).
    func replyBecameFinal() { breaks.replyFinal(at: Self.clock()); poke() }
    /// Set by the pipeline.
    var signals: () -> IdleSignals = { IdleSignals() }
    /// How often the conditions are looked at again while work is waiting or running.
    var tick: Duration = .milliseconds(250)

    private(set) var jobs: [IdleJob] = []
    #if DEBUG
    /// Harness: the jobs (by name) the runner skips.
    var debugHeld = Set<String>()
    #endif
    private(set) var runningJob: String?
    private var runningUsesChatModel = false
    private var deferredForCamera = false
    private var stop: IdleStop?
    private var runner: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    /// Something may be left to do: set by `poke()` and by a stopped job, cleared when every job reports no work.
    private(set) var pending = false

    // Counters for the harness and tests.
    private(set) var runs: [String: Int] = [:]
    private(set) var stops: [String: Int] = [:]
    private(set) var lastStopReason: String?
    private(set) var maxConcurrent = 0
    private var concurrent = 0

    func register(_ job: IdleJob) {
        jobs.removeAll { $0 === job }
        jobs.append(job)
        jobs.sort { $0.order < $1.order }
    }

    // MARK: Inputs

    /// There may be new work (a turn was saved, a turn ended, a model arrived). Starts it when this is a break.
    func poke() {
        pending = true
        evaluate()
    }

    /// Looks at the conditions: stops the running job when the break is over, starts the next one when it is a break.
    func evaluate() {
        let s = signals()
        if runner != nil {
            if let why = s.blocker { requestStop(why) }
            else if s.cameraPreDecode, runningUsesChatModel { requestStop("camera-pre-decode") }
            else { checkPreemption() }
            return
        }
        guard pending else { stopTicker(); return }
        guard s.isBreak, !s.isPaused, !awaitingBargeInWords else { startTicker(); return }
        start()
    }

    /// Speech started. During playback this is not a reason to stop: only a confirmed barge-in is.
    func speechStarted(playbackActive: Bool) {
        bargeInAt = nil
        if !playbackActive { requestStop("speech") }
    }

    /// The user spoke over the reply. Their words are recognised a moment later, so nothing starts in between.
    func bargeInConfirmed() {
        bargeInAt = ContinuousClock.now
        requestStop("barge-in")
    }
    /// How long after a confirmed barge-in the first recognised words are waited for.
    var bargeInWordsWait: Duration = .seconds(3)
    private var bargeInAt: ContinuousClock.Instant?
    private var awaitingBargeInWords: Bool {
        guard let bargeInAt else { return false }
        if ContinuousClock.now - bargeInAt < bargeInWordsWait { return true }
        self.bargeInAt = nil
        return false
    }
    /// A tap or typed input.
    func userInput() { requestStop("input") }
    func turnStarted() { bargeInAt = nil; breaks.utteranceAccepted(at: Self.clock()); requestStop("turn") }
    /// The router warms the local model for a hedged remote turn.
    func hedgeWarmup() { requestStop("hedge-warmup") }
    /// The router is about to warm the local model: the running job stops first and the call returns when it has (4.5: the warm-up and
    /// the idle jobs are mutually exclusive through the scheduler).
    func hedgeWarmupSettled() async {
        hedgeWarmup()
        await settle()
    }
    func appResignedActive() { requestStop("inactive") }

    /// Reset chat: running work stops and partial work is discarded.
    func reset() { breaks.reset(); discard("reset") }
    /// The model, persona or context size changed.
    func configurationChanged() { discard("configuration") }

    private func discard(_ reason: String) {
        requestStop(reason)
        let jobs = jobs
        let running = runner
        Task { @MainActor in
            await running?.value   // the stopped job has returned: nothing writes after the discard
            jobs.forEach { $0.discardProgress() }
            self.poke()
        }
    }

    /// Returns when no job is running (tests, harness).
    func settle() async { await runner?.value }

    // MARK: Running

    /// What the running job was at when each stop was requested (set by the pipeline; the checks read it): the job and its progress.
    var stopSnapshot: () -> [String: Any] = { [:] }
    private(set) var stopStates: [String: [String: Any]] = [:]

    /// Jobs that could not work in the running pass: not asked to preempt again before the next pass.
    private var passIdle = Set<ObjectIdentifier>()
    private var preemptCheck: Task<Void, Never>?

    /// A load the conversation asked for (a search found the search model not loaded) is served at the next chunk boundary of the running
    /// job, not after the whole backlog of a job of a lower order: the running job stops, keeps its progress and the next pass starts with the load.
    private func checkPreemption() {
        guard preemptCheck == nil, stop?.requested == false, let running = jobs.first(where: { $0.name == runningJob }) else { return }
        let candidates = jobs.filter { $0.preemptsRunningJob && $0.order < running.order && !passIdle.contains(ObjectIdentifier($0)) }
        guard !candidates.isEmpty else { return }
        preemptCheck = Task { @MainActor [weak self] in
            defer { self?.preemptCheck = nil }
            for job in candidates {
                guard let self, self.stop?.requested == false, self.runningJob == running.name else { return }
                if await job.hasWork() {
                    guard self.runningJob == running.name else { return }
                    self.requestStop("load")
                    return
                }
            }
        }
    }

    private func requestStop(_ reason: String) {
        guard let stop, !stop.requested else { return }
        stops[reason, default: 0] += 1
        if let job = runningJob { stopStates[reason] = stopSnapshot().merging(["job": job]) { _, new in new } }
        lastStopReason = reason
        logger.info("[idle] stop job=\(self.runningJob ?? "-") reason=\(reason)")
        stop.request()
    }

    private func start() {
        stopTicker()
        let stop = IdleStop()
        self.stop = stop
        runner = Task { @MainActor [weak self] in
            await self?.runPass(stop)
            guard let self else { return }
            self.runner = nil
            self.stop = nil
            self.runningJob = nil; self.runningUsesChatModel = false
            if self.pending { self.startTicker() }
        }
        startTicker()
    }

    /// One pass: jobs in order, each until it has nothing left, until all are done or a stop is requested.
    private func runPass(_ stop: IdleStop) async {
        var idle = Set<ObjectIdentifier>()   // jobs that could not work in this pass
        passIdle = idle
        defer { passIdle = [] }
        while !stop.requested {
            var next: IdleJob?
            for job in jobs where !idle.contains(ObjectIdentifier(job)) {
                #if DEBUG
                if debugHeld.contains(job.name) { continue }
                #endif
                // Camera pre-decode owns the chat model (4.5): its jobs wait, and stay pending for when it stops.
                if job.usesChatModel, signals().cameraPreDecode { deferredForCamera = true; continue }
                if await job.hasWork() { next = job; break }
            }
            if stop.requested { return }
            guard let job = next else {
                pending = deferredForCamera
                deferredForCamera = false
                return
            }
            runningJob = job.name
            runningUsesChatModel = job.usesChatModel
            runs[job.name, default: 0] += 1
            concurrent += 1
            maxConcurrent = max(maxConcurrent, concurrent)
            logger.info("[idle] run job=\(job.name)")
            let t0 = Self.clock()
            let worked = await job.run(stop: stop)
            if job.order < Self.buildReadOrder { breaks.higherPriorityJob(seconds: Self.clock() - t0) }
            concurrent -= 1
            runningJob = nil; runningUsesChatModel = false
            if !worked { idle.insert(ObjectIdentifier(job)); passIdle = idle }
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let tick = self?.tick else { return }
                try? await Task.sleep(for: tick)
                guard let self, !Task.isCancelled else { return }
                if !self.pending && self.runner == nil { self.ticker = nil; return }
                self.evaluate()
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    var json: [String: Any] {
        let s = signals()
        return ["running": runningJob ?? NSNull(), "pending": pending, "break": s.isBreak, "paused": s.isPaused,
                "blocker": s.blocker ?? NSNull(), "runs": runs, "stops": stops, "stopStates": stopStates, "lastStop": lastStopReason ?? NSNull(),
                "maxConcurrent": maxConcurrent, "jobs": jobs.map(\.name),
                "breakSeconds": breaks.mean ?? NSNull(), "breakSamples": breaks.count]
    }
}

// MARK: - Search model load

/// Order 25 (4.5: the load a search asked for, and the load after launch or the background, is served at the next break and is not
/// the embedding backlog): loads the search model when it is on the device, fits now and is needed. It sits ahead of the notes, so a
/// note backlog that takes every break cannot keep the model away from a search. The vectors themselves stay the embedding job's work (order 40).
@MainActor
final class EmbedderLoadJob: IdleJob {
    nonisolated static let jobOrder = 25
    let name = "embedder-load"
    let order = EmbedderLoadJob.jobOrder
    var preemptsRunningJob: Bool { true }
    private let model: EmbedderModel
    private let embedder: MemoryEmbedder
    private(set) var loads = 0

    init(model: EmbedderModel, embedder: MemoryEmbedder = .shared) {
        self.model = model
        self.embedder = embedder
    }

    func hasWork() async -> Bool {
        model.yieldIfTight()
        guard model.state == .ready, model.fitsNow, !model.isLoaded else { return false }
        // After a memory warning it comes back only when a search asked for it.
        return !model.freedByMemoryWarning || embedder.wanted.value
    }

    func run(stop: IdleStop) async -> Bool {
        guard await model.loadIfPossible() else { return false }
        loads += 1
        return true
    }

    func discardProgress() {}

    var json: [String: Any] { ["loads": loads] }
}

// MARK: - Embedding job

/// Writes the search vector of every saved turn that has text (context plan 4.9), one text at a time.
@MainActor
final class EmbeddingJob: IdleJob {
    let name = "embedding"
    let order = 40

    private let store: TimelineStore
    private let model: EmbedderModel
    private let embedder: MemoryEmbedder
    /// Rows up to here have their vector.
    private var cursor: Int64 = 0
    private(set) var embedded = 0
    private(set) var failed = 0
    private(set) var stoppedMidText = 0
    /// Entries (by id) whose text could not be embedded: left alone, so the job does not ask for them again.
    private var skipped = Set<String>()
    private(set) var embeddedEntries = 0

    init(store: TimelineStore, model: EmbedderModel, embedder: MemoryEmbedder = .shared) {
        self.store = store
        self.model = model
        self.embedder = embedder
    }

    nonisolated static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    private func nextRows(_ limit: Int) async -> [TimelineTurn] {
        (try? await store.turnsWithoutVector(model: embedder.modelID, afterSeq: cursor, limit: limit)) ?? []
    }

    func hasWork() async -> Bool {
        model.yieldIfTight()
        guard model.state == .ready, model.fitsNow else { return false }
        // Loading is work too: after launch and after the background, or when a search missed the model. After a
        // memory warning it comes back only for one of those needs or for turns waiting for a vector.
        if !model.isLoaded, !model.freedByMemoryWarning || embedder.wanted.value { return true }
        if !(await nextRows(1)).isEmpty { return true }
        return !(await nextEntries(1)).isEmpty
    }

    /// Notes, summaries and facts that wait for a vector (4.9), leaving out the ones that could not be embedded.
    private func nextEntries(_ limit: Int) async -> [TimelineStore.EntryToEmbed] {
        ((try? await store.entriesWithoutVector(model: embedder.modelID, limit: limit + skipped.count)) ?? []).filter { !skipped.contains($0.ref) }.prefix(limit).map { $0 }
    }

    func run(stop: IdleStop) async -> Bool {
        let wasLoaded = model.isLoaded
        guard await model.loadIfPossible() else { return false }
        let abort = embedder.abort
        let run = abort.beginRun()
        defer { abort.endRun(run) }
        stop.onRequest { abort.stop(run: run) }
        var worked = !wasLoaded
        while !stop.requested {
            let rows = await nextRows(16)
            if rows.isEmpty { break }
            for row in rows {
                if stop.requested { return worked }
                do {
                    let v = try await embedder.embed(row.text, query: false)
                    try await store.putVector(of: row, model: embedder.modelID, vector: v)
                    embedded += 1
                    worked = true
                } catch let e as EmbedderError where e.description == EmbedderError.stopped.description {
                    stoppedMidText += 1
                    // A stop: the text is embedded at the next break. A query that went first: the text is tried again now.
                    if stop.requested || abort.requested || !embedder.loadedFlag.value { return worked }   // stopped, or being freed
                    await Task.yield()
                    break
                } catch {
                    failed += 1
                    logger.error("[idle] embedding seq=\(row.seq) failed: \(String(describing: error))")
                    if !embedder.loadedFlag.value { return worked }   // freed under us (memory warning, background)
                }
                cursor = max(cursor, row.seq)
            }
        }
        // Then the notes, summaries and facts (4.9), one text at a time, the same way.
        while !stop.requested {
            let entries = await nextEntries(16)
            if entries.isEmpty { break }
            for e in entries {
                if stop.requested { return worked }
                do {
                    let v = try await embedder.embed(e.text, query: false)
                    try await store.putEntryVector(e, model: embedder.modelID, vector: v)
                    embeddedEntries += 1
                    worked = true
                } catch let err as EmbedderError where err.description == EmbedderError.stopped.description {
                    stoppedMidText += 1
                    if stop.requested || abort.requested || !embedder.loadedFlag.value { return worked }
                    await Task.yield()
                    break
                } catch {
                    failed += 1
                    skipped.insert(e.ref)
                    logger.error("[idle] embedding \(e.kind) \(e.ref) failed: \(String(describing: error))")
                    if !embedder.loadedFlag.value { return worked }
                }
            }
        }
        return worked
    }

    /// Vectors belong to saved turns, which a reset or a model change does not remove: nothing to drop.
    func discardProgress() {}

    var json: [String: Any] { ["embedded": embedded, "embeddedEntries": embeddedEntries, "failed": failed, "stoppedMidText": stoppedMidText, "cursor": cursor] }
}

// MARK: - Engine jobs (context plan 4.4, 4.5)

/// A compaction step: what is built, from where, and why it is due.
struct BuildStep: Equatable, Sendable {
    var path: StepPath
    var plan: CompactionStep.Plan
    /// The message index the next prompt's history starts at, and the content anchor of that message (the window start the next turn
    /// uses once the build is in place).
    var keepFrom: Int
    var anchor: String?
    /// Started by the harness (`side_build`), not by the trigger.
    var forced = false
}

/// What the prewarm and the build read need from the local model: the provider, or a fake in the tests.
@MainActor
protocol BackgroundEngine: AnyObject {
    /// Connects `stop` to the engine's job stop flag (cleared first): a stop request sets it from any thread.
    func attach(stop: IdleStop)
    /// The prompt the next turn starts with, up to the user's text (the boundary of 4.4); nil when there is nothing to read ahead.
    func prewarmTarget() async -> JobTarget?
    /// Reads one chunk of `target` into `lane`.
    func advance(_ lane: JobLane, _ target: JobTarget) async throws -> JobProgress
    /// The step that is due, or the one in progress; nil when none.
    func buildStep() async -> BuildStep?
    /// The prompt the step builds, rendered now (the check before every chunk and before the swap).
    func buildTarget(_ step: BuildStep) async -> JobTarget?
    /// Moves the finished build to sequence 0; the next turn's window starts where the step's does.
    func swapBuild(_ step: BuildStep, _ target: JobTarget) async throws -> JobSwapReport?
    /// Mechanism 1: sequence 0 is rewritten in place.
    func rewriteInPlace(_ step: BuildStep, _ target: JobTarget) async throws -> Bool
    /// Drops the build and its progress.
    func discardBuild() async
}

/// Order 10: once the reply is final, reads the stored form of the last exchange up to the start of the next user message (4.4), so the
/// next turn reads only its new message. Models that cannot trim take the exchange-boundary checkpoint there.
@MainActor
final class PrewarmJob: IdleJob {
    nonisolated static let jobName = "prewarm"
    let name = PrewarmJob.jobName
    let order = 10
    let usesChatModel = true
    private let engine: BackgroundEngine
    /// Every exchange is final (played to its end or cut by a barge-in, stored text settled).
    private let exchangesFinal: () -> Bool
    /// The last target read to its end: nothing is left to do until the conversation changes.
    private(set) var doneKey: Int?
    private(set) var reads = 0
    private(set) var tokensRead = 0

    init(engine: BackgroundEngine, exchangesFinal: @escaping () -> Bool) {
        self.engine = engine
        self.exchangesFinal = exchangesFinal
    }

    func hasWork() async -> Bool {
        guard exchangesFinal(), let t = await engine.prewarmTarget() else { return false }
        return t.key != doneKey
    }

    func run(stop: IdleStop) async -> Bool {
        engine.attach(stop: stop)
        var worked = false
        while !stop.requested {
            // The prompt is rendered again before every chunk: a changed reply or history sends the read back to the last match.
            guard exchangesFinal(), let t = await engine.prewarmTarget(), t.key != doneKey else { return worked }
            let p: JobProgress
            do { p = try await engine.advance(.live, t) } catch {
                logger.error("[idle] prewarm failed: \(error.localizedDescription)")
                return worked
            }
            if p.tokensRead > 0 { worked = true; reads += 1; tokensRead += p.tokensRead }
            if p.stopped || p.noRoom || p.refused { return worked }
            if p.complete { doneKey = t.key; return worked }
            if p.chunks == 0, p.backedFrom == nil { return worked }
        }
        return worked
    }

    func discardProgress() { doneKey = nil }

    var json: [String: Any] { ["reads": reads, "tokensRead": tokensRead, "doneKey": doneKey ?? NSNull()] }
}

/// Order 20: reads the next prompt for a due compaction step in the breaks (4.4) and swaps it in. Stopped work keeps its progress in the
/// engine and goes on at the next break; the prompt is rendered again before every chunk and before the swap, and the swap happens only
/// when every exchange is final.
@MainActor
final class BuildReadJob: IdleJob {
    nonisolated static let jobName = "build-read"
    let name = BuildReadJob.jobName
    let order = IdleWork.buildReadOrder
    let usesChatModel = true
    private let engine: BackgroundEngine
    private let exchangesFinal: () -> Bool
    private(set) var swaps = 0
    private(set) var tokensRead = 0
    private(set) var restarts = 0

    init(engine: BackgroundEngine, exchangesFinal: @escaping () -> Bool) {
        self.engine = engine
        self.exchangesFinal = exchangesFinal
    }

    func hasWork() async -> Bool { await engine.buildStep() != nil }

    func run(stop: IdleStop) async -> Bool {
        engine.attach(stop: stop)
        var worked = false
        while !stop.requested {
            guard let step = await engine.buildStep(), let target = await engine.buildTarget(step) else { return worked }
            do {
                if step.path == .inPlace {
                    // The live prompt itself changes: only when every exchange is final.
                    guard exchangesFinal() else { return worked }
                    if try await engine.rewriteInPlace(step, target) { swaps += 1; return true }
                    return worked
                }
                let p = try await engine.advance(.build, target)
                if p.tokensRead > 0 { worked = true; tokensRead += p.tokensRead }
                if p.backedFrom != nil { restarts += 1 }
                if p.stopped || p.noRoom { return worked }
                if p.complete {
                    guard exchangesFinal() else { return worked }
                    // The check before the swap: the prompt rendered again must be the one that was read.
                    guard let again = await engine.buildTarget(step), again.key == target.key else { continue }
                    if try await engine.swapBuild(step, again) != nil { swaps += 1; return true }
                    return worked
                }
                if p.chunks == 0, p.backedFrom == nil { return worked }
            } catch {
                logger.error("[idle] build read failed: \(error.localizedDescription)")
                return worked
            }
        }
        return worked
    }

    /// Reset, or a model, persona or context change: the build no longer applies.
    func discardProgress() { Task { @MainActor in await engine.discardBuild() } }

    var json: [String: Any] { ["swaps": swaps, "tokensRead": tokensRead, "restarts": restarts] }
}
