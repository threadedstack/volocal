import Foundation
import os

private let logger = VLog.logger("idle")

extension Notification.Name {
    /// The chat model was loaded or unloaded (a context size change is a reload), or the persona was applied.
    static let conversationSetupChanged = Notification.Name("volocal.conversationSetupChanged")
}

/// Stop request for the running idle job. The job checks `requested` at every boundary of its work.
final class IdleStop: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (requested: false, handler: (@Sendable () -> Void)?.none))

    var requested: Bool { state.withLock { $0.requested } }

    /// Runs `handler` when the stop is requested (at once when it already was): for work that can be cut inside a step.
    func onRequest(_ handler: @escaping @Sendable () -> Void) {
        let fire = state.withLock { s -> Bool in
            if s.requested { return true }
            s.handler = handler
            return false
        }
        if fire { handler() }
    }

    func request() {
        let handler = state.withLock { s -> (@Sendable () -> Void)? in
            guard !s.requested else { return nil }
            s.requested = true
            defer { s.handler = nil }
            return s.handler
        }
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
}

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
    var thermalHot = false
    var lowPower = false

    /// A break (plan 4.5): the app is active, the LLM is not generating, TTS has finished synthesising and no turn
    /// is in progress.
    var isBreak: Bool { appActive && !llmGenerating && !ttsSynthesising && !turnInProgress && !userSpeaking && !modelLoading }
    /// Thermal serious or critical, or Low Power Mode: the running job pauses, nothing new starts.
    var isPaused: Bool { thermalHot || lowPower }

    var blocker: String? {
        if !appActive { return "inactive" }
        if turnInProgress { return "turn" }
        if llmGenerating { return "generating" }
        if ttsSynthesising { return "synthesising" }
        if userSpeaking { return "speech" }
        if modelLoading { return "model-load" }
        if thermalHot { return "thermal" }
        if lowPower { return "low-power" }
        return nil
    }
}

/// Runs background jobs in the breaks of the conversation, one at a time, and gets out of the way the moment the
/// conversation needs the phone (context plan 4.5).
@MainActor
final class IdleWork {
    /// Set by the pipeline.
    var signals: () -> IdleSignals = { IdleSignals() }
    /// How often the conditions are looked at again while work is waiting or running.
    var tick: Duration = .milliseconds(250)

    private(set) var jobs: [IdleJob] = []
    private(set) var runningJob: String?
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
    func turnStarted() { bargeInAt = nil; requestStop("turn") }
    /// The router warms the local model for a hedged remote turn.
    func hedgeWarmup() { requestStop("hedge-warmup") }
    func appResignedActive() { requestStop("inactive") }

    /// Reset chat: running work stops and partial work is discarded.
    func reset() { discard("reset") }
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

    private func requestStop(_ reason: String) {
        guard let stop, !stop.requested else { return }
        stops[reason, default: 0] += 1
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
            self.runningJob = nil
            if self.pending { self.startTicker() }
        }
        startTicker()
    }

    /// One pass: jobs in order, each until it has nothing left, until all are done or a stop is requested.
    private func runPass(_ stop: IdleStop) async {
        var idle = Set<ObjectIdentifier>()   // jobs that could not work in this pass
        while !stop.requested {
            var next: IdleJob?
            for job in jobs where !idle.contains(ObjectIdentifier(job)) {
                if await job.hasWork() { next = job; break }
            }
            if stop.requested { return }
            guard let job = next else {
                pending = false
                return
            }
            runningJob = job.name
            runs[job.name, default: 0] += 1
            concurrent += 1
            maxConcurrent = max(maxConcurrent, concurrent)
            logger.info("[idle] run job=\(job.name)")
            let worked = await job.run(stop: stop)
            concurrent -= 1
            runningJob = nil
            if !worked { idle.insert(ObjectIdentifier(job)) }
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
                "blocker": s.blocker ?? NSNull(), "runs": runs, "stops": stops, "lastStop": lastStopReason ?? NSNull(),
                "maxConcurrent": maxConcurrent, "jobs": jobs.map(\.name)]
    }
}

// MARK: - Embedding job

/// Writes the search vector of every saved turn of at least three words (context plan 4.9), one text at a time.
@MainActor
final class EmbeddingJob: IdleJob {
    let name = "embedding"
    let order = 40
    nonisolated static let minWords = 3

    private let store: TimelineStore
    private let model: EmbedderModel
    private let embedder: MemoryEmbedder
    /// Rows up to here have their vector or were skipped. Kept in memory: a relaunch looks at the short rows again.
    private var cursor: Int64 = 0
    private(set) var embedded = 0
    private(set) var failed = 0
    private(set) var stoppedMidText = 0

    init(store: TimelineStore, model: EmbedderModel, embedder: MemoryEmbedder = .shared) {
        self.store = store
        self.model = model
        self.embedder = embedder
    }

    nonisolated static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    private func nextRows(_ limit: Int) async -> [TimelineTurn] {
        while true {
            guard let rows = try? await store.turnsWithoutVector(model: embedder.modelID, afterSeq: cursor, limit: limit), !rows.isEmpty else { return [] }
            let wanted = rows.filter { Self.wordCount($0.text) >= Self.minWords }
            if !wanted.isEmpty { return wanted }
            cursor = rows[rows.count - 1].seq   // only short rows in this page: look further
        }
    }

    func hasWork() async -> Bool {
        model.yieldIfTight()
        guard model.state == .ready, model.fitsNow else { return false }
        // Loading is work too: after launch and after the background, or when a search missed the model. After a
        // memory warning it comes back only for one of those needs or for turns waiting for a vector.
        if !model.isLoaded, !model.freedByMemoryWarning || embedder.wanted.value { return true }
        return !(await nextRows(1)).isEmpty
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
        return worked
    }

    /// Vectors belong to saved turns, which a reset or a model change does not remove: nothing to drop.
    func discardProgress() {}

    var json: [String: Any] { ["embedded": embedded, "failed": failed, "stoppedMidText": stoppedMidText, "cursor": cursor] }
}
