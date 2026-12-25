import XCTest
@testable import Volocal

// target: sim (the engine jobs over a fake engine and fed signals: no model, audio or performance dependency)
@MainActor
final class BackgroundJobTests: XCTestCase {
    /// A fake engine: the prompt is a list of token ids; the lane holds a prefix of it and reads `chunk` ids per call, like the context's
    /// `jobAdvance`, which first goes back to where the lane still matches the target.
    private final class FakeEngine: BackgroundEngine {
        var live: [Int] = []
        var build: [Int] = []
        var prompt: [Int] = []          // what the next turn starts with, rendered now
        var buildPrompt: [Int] = []     // what the step builds
        var step: BuildStep?
        var chunk = 4
        var stopFlag: IdleStop?
        var advances: [(JobLane, Int)] = []
        var swaps = 0
        var discards = 0
        var rewrites = 0
        var swapAttempts = 0
        var refuse = false   // the live lane is asked to read more than a prewarm may (a lost sequence)
        var onAdvance: (() -> Void)?
        /// A read takes this long (a chunk of the real engine), so a test can look at a job that is running.
        var delay: Duration?

        func attach(stop: IdleStop) { stopFlag = stop }
        private func target(_ p: [Int]) -> JobTarget {
            JobTarget(renderA: p.map(String.init).joined(separator: ","), renderB: "", prefixText: "", addSpecial: false, images: [], hints: PrefixHints())
        }
        func prewarmTarget() async -> JobTarget? { prompt.isEmpty ? nil : target(prompt) }
        func buildStep() async -> BuildStep? { step }
        func buildTarget(_ step: BuildStep) async -> JobTarget? { target(buildPrompt) }
        func advance(_ lane: JobLane, _ t: JobTarget) async throws -> JobProgress {
            if let delay { try await Task.sleep(for: delay) }
            let want = (lane == .live ? prompt : buildPrompt)
            var held = lane == .live ? live : build
            var p = JobProgress()
            p.total = want.count
            if refuse, lane == .live { p.refused = true; return p }
            var common = 0
            while common < min(held.count, want.count), held[common] == want[common] { common += 1 }
            if held.count > common { p.backedFrom = held.count; p.backedTo = common; held = Array(held[0..<common]) }
            if stopFlag?.requested == true { p.stopped = true } else if held.count < want.count {
                let end = min(want.count, held.count + chunk)
                p.tokensRead = end - held.count; p.cellsRead = p.tokensRead; p.chunks = 1
                held += want[held.count..<end]
                advances.append((lane, p.tokensRead))
                onAdvance?()
            }
            if lane == .live { live = held } else { build = held }
            p.done = held.count
            p.complete = held == want
            return p
        }
        func swapBuild(_ step: BuildStep, _ target: JobTarget) async throws -> JobSwapReport? {
            swapAttempts += 1
            guard build == buildPrompt else { return nil }
            live = build; build = []; swaps += 1; self.step = nil
            return JobSwapReport(way: .seqCopy)
        }
        func rewriteInPlace(_ step: BuildStep, _ target: JobTarget) async throws -> Bool { rewrites += 1; self.step = nil; return true }
        func discardBuild() async { build = []; discards += 1 }
    }

    private var signals = IdleSignals()
    private func scheduler() -> IdleWork {
        let w = IdleWork()
        w.tick = .milliseconds(10)
        w.signals = { [unowned self] in self.signals }
        return w
    }
    private func wait(_ what: String, timeout: Double = 5, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { return XCTFail("timeout waiting for \(what)") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    private let dueStep = BuildStep(path: .sharedCells, plan: CompactionStep.Plan(due: true, leaving: 2, build: 8, k: 1, threshold: 0), keepFrom: 4, anchor: "user|x")

    // MARK: Prewarm

    func testPrewarmWaitsForAFinalReply() async {
        let e = FakeEngine(); e.prompt = Array(0..<10)
        var final = false
        let job = PrewarmJob(engine: e, exchangesFinal: { final })
        let w = scheduler(); w.register(job)
        w.poke()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(e.live.isEmpty, "a reply still playing: nothing is read ahead")
        final = true   // playback ended: the pipeline pokes
        w.poke()
        await wait("prewarm") { e.live == e.prompt && !w.pending }
        XCTAssertEqual(e.advances.map(\.1), [4, 4, 2], "read in chunks")
    }

    func testPrewarmReadsOnlyWhatChangedAndNeverTwiceTheSameTarget() async {
        let e = FakeEngine(); e.prompt = Array(0..<10); e.live = Array(0..<6)   // a turn left the prompt up to token 6 in the cells
        let job = PrewarmJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("prewarm") { e.live == e.prompt && !w.pending }
        XCTAssertEqual(e.advances.map(\.1), [4], "only the missing tokens are read")
        let reads = job.reads
        w.poke()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(job.reads, reads, "the same prompt is not read again")
        e.prompt += [10, 11]   // the conversation changed
        w.poke()
        await wait("second prewarm") { e.live == e.prompt }
        XCTAssertEqual(job.reads, reads + 1)
    }

    func testPrewarmNeverReadsTheWindowAfterALostSequence() async {
        let e = FakeEngine(); e.prompt = Array(0..<10); e.refuse = true
        let job = PrewarmJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("pass over") { !w.pending }
        XCTAssertTrue(e.live.isEmpty, "nothing was read: the first turn reads what the fitter keeps (4.4, bounded read)")
        XCTAssertNil(job.doneKey)
        XCTAssertEqual(job.reads, 0)
    }

    // MARK: Triggers

    func testEachTriggerStopsTheBuildReadAndItResumesWithItsProgressKept() async {
        let triggers: [(String, (IdleWork) -> Void)] = [
            ("speech", { $0.speechStarted(playbackActive: false) }), ("barge-in", { $0.bargeInConfirmed() }), ("input", { $0.userInput() }),
            ("turn", { $0.turnStarted() }), ("hedge-warmup", { $0.hedgeWarmup() }), ("inactive", { $0.appResignedActive() }),
        ]
        for (reason, trigger) in triggers {
            signals = IdleSignals()
            let e = FakeEngine(); e.chunk = 1; e.buildPrompt = Array(0..<400); e.step = dueStep
            let job = BuildReadJob(engine: e, exchangesFinal: { true })
            let w = scheduler(); w.register(job)
            e.delay = .milliseconds(2)
            w.poke()
            await wait("\(reason) start") { e.build.count >= 3 }
            signals.turnInProgress = true
            trigger(w)
            XCTAssertEqual(w.lastStopReason, reason)
            await w.settle()
            let kept = e.build
            XCTAssertGreaterThanOrEqual(kept.count, 3)
            XCTAssertLessThan(kept.count, 400, "\(reason): stopped")
            try? await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(e.build, kept, "\(reason): nothing runs until the next break")
            XCTAssertEqual(e.discards, 0, "\(reason): the progress is kept")
            signals = IdleSignals()
            w.poke()
            await wait("\(reason) resumed") { e.build.count > kept.count }
            XCTAssertEqual(Array(e.build.prefix(kept.count)), kept, "\(reason): it goes on from where it stopped")
            e.step = nil
            w.reset()
        }
    }

    func testTheStopFlagReachesTheEngine() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.chunk = 1; e.delay = .milliseconds(2); e.buildPrompt = Array(0..<400); e.step = dueStep
        let job = BuildReadJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("running") { e.build.count >= 2 }
        w.turnStarted()
        XCTAssertEqual(e.stopFlag?.requested, true)
        await w.settle()
    }

    // MARK: Build

    func testTheBuildRestartsFromTheLastMatchingPointWhenHistoryChanges() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.chunk = 4; e.buildPrompt = Array(0..<20); e.step = dueStep
        let job = BuildReadJob(engine: e, exchangesFinal: { false })   // not final: it reads but does not swap
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("read") { e.build == e.buildPrompt }
        // A barge-in changed the last reply: the tail of the prompt differs from token 13 on.
        e.buildPrompt = Array(0..<13) + [900, 901, 902, 903, 904, 905]
        w.poke()
        await wait("restart") { e.build == e.buildPrompt }
        XCTAssertGreaterThanOrEqual(job.restarts, 1)
        XCTAssertEqual(Array(e.build.prefix(13)), Array(0..<13), "everything before the change was kept")
        XCTAssertEqual(e.swaps, 0, "no swap while an exchange is not final")
    }

    func testTheSwapWaitsForFinalExchangesAndChecksThePromptOnceMore() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.chunk = 8; e.buildPrompt = Array(0..<16); e.step = dueStep
        var final = false
        let job = BuildReadJob(engine: e, exchangesFinal: { final })
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("built") { e.build == e.buildPrompt }
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(e.swaps, 0)
        final = true
        w.poke()
        await wait("swapped") { e.swaps == 1 }
        XCTAssertEqual(e.live, e.buildPrompt, "the swapped prompt is the built one")
        XCTAssertEqual(job.swaps, 1)
    }

    func testAPromptThatChangedBeforeTheSwapIsReadAgainNotSwapped() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.chunk = 8; e.buildPrompt = Array(0..<16); e.step = dueStep
        var calls = 0
        let job = BuildReadJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        e.onAdvance = { [unowned e] in calls += 1; if calls == 2 { e.buildPrompt = Array(0..<10) + [77, 78, 79, 80, 81, 82] } }   // changes as the build completes
        w.poke()
        await wait("swapped") { e.swaps == 1 }
        XCTAssertEqual(e.live, e.buildPrompt)
        XCTAssertTrue(e.live.contains(77), "the swapped prompt is the canonical render at swap time")
    }

    func testInPlaceStepRewritesOnlyWhenFinal() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.step = BuildStep(path: .inPlace, plan: CompactionStep.Plan(due: true, leaving: 1, build: 0, k: nil, threshold: 0), keepFrom: 2, anchor: nil)
        e.buildPrompt = [1, 2, 3]
        var final = false
        let job = BuildReadJob(engine: e, exchangesFinal: { final })
        let w = scheduler(); w.register(job)
        w.poke()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(e.rewrites, 0)
        final = true; w.poke()
        await wait("rewrite") { e.rewrites == 1 }
    }

    func testResetAndConfigurationChangesDropTheBuild() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.buildPrompt = Array(0..<8)
        let job = BuildReadJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        w.reset()
        await wait("reset discards") { e.discards >= 1 }
        w.configurationChanged()
        await wait("configuration discards") { e.discards >= 2 }
    }

    // MARK: Exclusion with the hedge warm-up

    func testTheHedgeWarmupStopsTheRunningJobAndReturnsAfterIt() async {
        signals = IdleSignals()
        let e = FakeEngine(); e.chunk = 1; e.delay = .milliseconds(2); e.buildPrompt = Array(0..<400); e.step = dueStep
        let job = BuildReadJob(engine: e, exchangesFinal: { true })
        let w = scheduler(); w.register(job)
        w.poke()
        await wait("running") { e.build.count >= 2 }
        XCTAssertNotNil(w.runningJob)
        signals.llmGenerating = true   // the hedged remote turn is being answered: it is not a break
        await w.hedgeWarmupSettled()
        XCTAssertNil(w.runningJob, "no job is on the context when the warm-up goes on")
        XCTAssertEqual(w.lastStopReason, "hedge-warmup")
        let n = e.build.count
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(e.build.count, n)
    }

    // MARK: The break `b` is measured from

    func testBreakMeterIsTheMeanGapAfterTheHigherPriorityJobs() {
        var b = BreakMeter()
        XCTAssertNil(b.mean)
        b.utteranceAccepted(at: 5)   // no reply was final: not a sample
        XCTAssertNil(b.mean)
        b.replyFinal(at: 10); b.higherPriorityJob(seconds: 1.5); b.utteranceAccepted(at: 20)   // 10 − 1.5
        XCTAssertEqual(b.mean!, 8.5, accuracy: 1e-9)
        b.replyFinal(at: 30); b.utteranceAccepted(at: 36)   // 6
        XCTAssertEqual(b.mean!, 7.25, accuracy: 1e-9)
        XCTAssertEqual(b.count, 2)
        b.higherPriorityJob(seconds: 3)   // outside a break: ignored
        b.replyFinal(at: 40); b.higherPriorityJob(seconds: 99); b.utteranceAccepted(at: 41)   // the prewarm took more than the break: 0, never negative
        XCTAssertEqual(b.count, 3)
        XCTAssertEqual(b.mean!, (8.5 + 6 + 0) / 3, accuracy: 1e-9)
        b.reset()
        XCTAssertNil(b.mean)
    }

    func testTheSchedulerMeasuresTheBreakAndTheTimeThePrewarmTook() async {
        signals = IdleSignals()
        let w = scheduler()
        let e = FakeEngine(); e.prompt = Array(0..<8)
        w.register(PrewarmJob(engine: e, exchangesFinal: { true }))
        w.replyBecameFinal()
        await wait("prewarm done") { e.live == e.prompt }
        await w.settle()
        try? await Task.sleep(for: .milliseconds(30))
        w.turnStarted()
        XCTAssertEqual(w.breaks.count, 1)
        XCTAssertGreaterThan(w.breaks.mean ?? -1, 0)
    }

    // MARK: Fit check at the trigger (MemoryEstimator)

    func testBuildFitCountsItsMemoryAgainstTheLimitLessTheHeadroom() {
        let limit: UInt64 = 4096 * 1_048_576
        let budget = limit - ContextSizing.headroomBytes
        XCTAssertEqual(MemoryEstimator.buildBudget(limit: limit), budget)
        XCTAssertTrue(MemoryEstimator.fitsBuild(extraBytes: 100, footprint: budget - 100, limit: limit))
        XCTAssertFalse(MemoryEstimator.fitsBuild(extraBytes: 101, footprint: budget - 100, limit: limit))
        XCTAssertFalse(MemoryEstimator.fitsBuild(extraBytes: 1, footprint: 0, limit: ContextSizing.headroomBytes))
    }

    func testMaxBuildContextCellsFollowsWhatIsLeft() {
        let g = ModelGeometry(arch: "llama", nLayer: 16, nEmbd: 2048, attnLayers: 16, kvHeads: 8, keyLength: 64, valueLength: 64, nVocab: 128_000, recurrentBytes: 0, contextLength: 8192)
        let p = ContextInitParams()
        let limit: UInt64 = 4096 * 1_048_576
        let budget = MemoryEstimator.buildBudget(limit: limit)
        let perCell = MemoryEstimator.kvBytesPerToken(g, params: p)
        let fixed = MemoryEstimator.buildContextBytes(geometry: g, params: p, cells: 0)
        let room = UInt64(perCell * 4096)
        let cells = MemoryEstimator.maxBuildContextCells(geometry: g, params: p, extraBytes: 0, footprint: budget - fixed - room, limit: limit)
        XCTAssertEqual(Double(cells), 4096, accuracy: Double(ContextSizing.granularity))
        XCTAssertEqual(MemoryEstimator.maxBuildContextCells(geometry: g, params: p, extraBytes: 0, footprint: budget, limit: limit), 0)
        // The build's checkpoints take from the same room.
        XCTAssertLessThan(MemoryEstimator.maxBuildContextCells(geometry: g, params: p, extraBytes: room / 2, footprint: budget - fixed - room, limit: limit), cells)
    }

    func testASecondContextTheMemoryCannotHoldBuildsAShorterTail() {
        let x = StepMeasurements(exchange: 100, readSpeed: 400, breakSeconds: 8)
        let ex = Array(repeating: 100, count: 40)
        let whole = CompactionStep.plan(path: .secondContext, free: 150, fixed: 500, exchanges: ex, notes: [], x)
        XCTAssertTrue(whole.due); XCTAssertTrue(whole.fits)
        XCTAssertEqual(whole.cells, whole.build + Int((whole.k.map { Double($0) * 100 } ?? 100).rounded(.up)))
        // A limit of half of that: the tail shrinks to the largest run whose cells fit, never below the newest exchange.
        let cut = CompactionStep.plan(path: .secondContext, free: 150, fixed: 500, exchanges: ex, notes: [], x, cellLimit: whole.cells / 2)
        XCTAssertTrue(cut.due); XCTAssertTrue(cut.fits)
        XCTAssertGreaterThan(cut.leaving, whole.leaving)
        XCTAssertLessThanOrEqual(cut.cells, whole.cells / 2)
        XCTAssertGreaterThan(CompactionStep.plan(path: .secondContext, free: 150, fixed: 500, exchanges: ex, notes: [], x, cellLimit: Int.max).cells, 0)
        // Not even the newest exchange fits: due, and not buildable.
        let none = CompactionStep.plan(path: .secondContext, free: 150, fixed: 500, exchanges: ex, notes: [], x, cellLimit: 10)
        XCTAssertTrue(none.due); XCTAssertFalse(none.fits)
        XCTAssertEqual(none.leaving, ex.count - 1)
    }

    func testCalibrationTellsTheMechanismAndASwapWay() throws {
        let c = try ContextCalibration.decode(Data(#"{"version":1,"models":{"m":{"arch":"a","mechanism":2,"swapWay":1,"systemTrimAccepted":false},"n":{"arch":"b"}}}"#.utf8))
        XCTAssertEqual(c.models["m"]?.buildMechanism, .sharedCells)
        XCTAssertEqual(c.models["m"]?.swapWayProven, .seqCopy)
        XCTAssertNil(c.models["n"]?.buildMechanism, "nothing proven: nothing is built")
        XCTAssertEqual(StepPath(.inPlace), .inPlace)
        XCTAssertEqual(StepPath(.secondContext), .secondContext)
    }
}
