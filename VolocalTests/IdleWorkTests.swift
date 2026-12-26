import XCTest
@testable import Volocal

// target: sim (scheduler logic with fake jobs and fed signals: no model, audio or performance dependency)
@MainActor
final class IdleWorkTests: XCTestCase {
    /// Work in small steps; a stop is honoured between steps and the steps done are kept.
    private final class FakeJob: IdleJob {
        let name: String
        let order: Int
        var remaining: Int
        private(set) var done = 0
        private(set) var discards = 0
        var log: [String]?
        var onStep: (() -> Void)?

        init(_ name: String, order: Int, steps: Int) { self.name = name; self.order = order; remaining = steps }

        func hasWork() async -> Bool { remaining > 0 }
        func run(stop: IdleStop) async -> Bool {
            var worked = false
            while remaining > 0, !stop.requested {
                try? await Task.sleep(for: .milliseconds(2))
                if stop.requested { break }
                remaining -= 1
                done += 1
                worked = true
                onStep?()
            }
            return worked
        }
        func discardProgress() { discards += 1 }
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

    func testWorkRunsOnlyInABreak() async {
        let blockers: [(String, (inout IdleSignals) -> Void)] = [
            ("inactive", { $0.appActive = false }), ("generating", { $0.llmGenerating = true }), ("synthesising", { $0.ttsSynthesising = true }),
            ("turn", { $0.turnInProgress = true }), ("speech", { $0.userSpeaking = true }),
            ("model-load", { $0.modelLoading = true }),
        ]
        for (name, set) in blockers {
            signals = IdleSignals()
            set(&signals)
            XCTAssertFalse(signals.isBreak, name)
            XCTAssertEqual(signals.blocker, name)
            let w = scheduler()
            let job = FakeJob("a", order: 10, steps: 3)
            w.register(job)
            w.poke()
            try? await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(job.done, 0, "\(name): nothing runs outside a break")
            XCTAssertTrue(w.pending)
            signals = IdleSignals()   // the break starts: the waiting work begins without another poke
            await wait("\(name) work") { job.remaining == 0 && w.runningJob == nil && !w.pending }
            XCTAssertEqual(job.done, 3)
        }
    }

    func testChatModelJobsWaitWhileCameraPreDecodeHasTheModel() async {
        class ModelJob: IdleJob {
            let name = "notes", order = 30, usesChatModel = true
            var remaining = 400, done = 0
            func hasWork() async -> Bool { remaining > 0 }
            func run(stop: IdleStop) async -> Bool {
                while remaining > 0, !stop.requested { try? await Task.sleep(for: .milliseconds(2)); remaining -= 1; done += 1 }
                return true
            }
            func discardProgress() {}
        }
        signals = IdleSignals()
        signals.cameraPreDecode = true
        XCTAssertTrue(signals.isBreak)
        let w = scheduler()
        let notes = ModelJob()
        let embedding = FakeJob("embedding", order: 40, steps: 3)
        w.register(notes); w.register(embedding)
        w.poke()
        await wait("embedding runs") { embedding.remaining == 0 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(notes.done, 0, "the chat-model job does not start while the camera pre-decode has the model")
        XCTAssertTrue(w.pending)
        signals.cameraPreDecode = false
        await wait("notes start") { notes.done >= 3 }
        signals.cameraPreDecode = true
        await wait("notes stop") { w.runningJob == nil }
        XCTAssertEqual(w.lastStopReason, "camera-pre-decode")
        let kept = notes.done
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(notes.done, kept)
        XCTAssertTrue(w.pending)
    }

    func testPlaybackOfSynthesisedAudioIsABreak() {
        // Only synthesis counts: the scheduler is never told about playback, and unconfirmed speech during it is ignored.
        XCTAssertTrue(IdleSignals(appActive: true, llmGenerating: false, ttsSynthesising: false, turnInProgress: false, userSpeaking: false).isBreak)
    }

    func testJobsRunOneAtATimeInOrder() async {
        let w = scheduler()
        var order: [String] = []
        let notes = FakeJob("notes", order: 30, steps: 4)
        let prewarm = FakeJob("prewarm", order: 10, steps: 4)
        let embedding = FakeJob("embedding", order: 40, steps: 4)
        for j in [notes, prewarm, embedding] {
            j.onStep = { [unowned j] in order.append(j.name) }
            w.register(j)
        }
        XCTAssertEqual(w.jobs.map(\.name), ["prewarm", "notes", "embedding"])
        w.poke()
        w.poke()
        await wait("all jobs") { embedding.remaining == 0 && w.runningJob == nil }
        XCTAssertEqual(order, Array(repeating: "prewarm", count: 4) + Array(repeating: "notes", count: 4) + Array(repeating: "embedding", count: 4))
        XCTAssertEqual(w.maxConcurrent, 1)
        XCTAssertFalse(w.pending)
    }

    func testEachTriggerStopsTheJobAndItsProgressIsKept() async {
        let triggers: [(String, (IdleWork) -> Void)] = [
            ("speech", { $0.speechStarted(playbackActive: false) }), ("barge-in", { $0.bargeInConfirmed() }), ("input", { $0.userInput() }),
            ("turn", { $0.turnStarted() }), ("hedge-warmup", { $0.hedgeWarmup() }), ("inactive", { $0.appResignedActive() }),
        ]
        for (reason, trigger) in triggers {
            signals = IdleSignals()
            let w = scheduler()
            let job = FakeJob("a", order: 10, steps: 400)
            w.register(job)
            w.poke()
            await wait("\(reason) start") { job.done >= 3 }
            signals.turnInProgress = true   // what the trigger announces is then visible in the signals
            trigger(w)
            XCTAssertEqual(w.lastStopReason, reason)
            XCTAssertEqual(w.stops[reason], 1)
            await w.settle()
            let kept = job.done
            XCTAssertGreaterThanOrEqual(kept, 3)
            XCTAssertLessThan(kept, 400, "\(reason): the job stopped")
            try? await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(job.done, kept, "\(reason): nothing runs until the next break")
            XCTAssertEqual(job.discards, 0)
            job.remaining = 5
            signals = IdleSignals()
            await wait("\(reason) resume") { job.remaining == 0 }
            XCTAssertEqual(job.done, kept + 5, "\(reason): work goes on from where it stopped")
        }
    }

    func testVoiceActivityDuringPlaybackDoesNotStopWorkButAConfirmedBargeInDoes() async {
        let w = scheduler()
        let job = FakeJob("a", order: 10, steps: 400)
        w.register(job)
        w.poke()
        await wait("start") { job.done >= 2 }
        w.speechStarted(playbackActive: true)
        XCTAssertNil(w.lastStopReason)
        let before = job.done
        await wait("still working") { job.done >= before + 3 }
        w.bargeInConfirmed()
        XCTAssertEqual(w.lastStopReason, "barge-in")
        signals.turnInProgress = true
        await w.settle()
        XCTAssertLessThan(job.done, 400)
    }

    func testNothingStartsBetweenABargeInAndItsWords() async {
        let w = scheduler()
        w.bargeInWordsWait = .milliseconds(200)
        let job = FakeJob("a", order: 10, steps: 4000)
        w.register(job)
        w.poke()
        await wait("start") { job.done >= 2 }
        w.bargeInConfirmed()
        await w.settle()
        let stopped = job.done
        try? await Task.sleep(for: .milliseconds(80))   // still a break by every signal: the words are not recognised yet
        XCTAssertEqual(job.done, stopped)
        XCTAssertEqual(w.runs["a"], 1)
        // No words ever arrive: the work goes on after the wait.
        await wait("resume") { job.done > stopped }
        w.reset()
        await w.settle()
    }

    func testResetAndConfigurationChangeDiscardPartialWork() async {
        for (reason, change) in [("reset", { (w: IdleWork) in w.reset() }), ("configuration", { (w: IdleWork) in w.configurationChanged() })] {
            signals = IdleSignals()
            let w = scheduler()
            let job = FakeJob("a", order: 10, steps: 400)
            let other = FakeJob("b", order: 20, steps: 0)
            w.register(job); w.register(other)
            w.poke()
            await wait("start") { job.done >= 2 }
            change(w)
            XCTAssertEqual(w.lastStopReason, reason)
            await wait("\(reason) discard") { job.discards == 1 && other.discards == 1 }
            job.remaining = 0
            await wait("\(reason) settle") { w.runningJob == nil && !w.pending }
        }
    }

    /// A long run asks `requested` thousands of times with its stop handler installed; the stop is then released on
    /// a thread with a small stack, as the iPhone's main thread has.
    func testAStopAskedManyTimesIsReleasedWithoutDeepRecursion() {
        let done = expectation(description: "released")
        let thread = Thread {
            var stop: IdleStop? = IdleStop()
            stop?.onRequest {}
            for _ in 0..<200_000 { XCTAssertFalse(stop?.requested ?? true) }
            stop = nil
            done.fulfill()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        wait(for: [done], timeout: 30)
    }

    func testLowPowerPausesTheJobAndItResumesWithProgressKept() async {
        let pauses: [(String, (inout IdleSignals, Bool) -> Void)] = [("low-power", { $0.lowPower = $1 })]
        for (reason, set) in pauses {
            signals = IdleSignals()
            let w = scheduler()
            let job = FakeJob("a", order: 10, steps: 60)
            w.register(job)
            w.poke()
            await wait("\(reason) start") { job.done >= 3 }
            set(&signals, true)
            XCTAssertTrue(signals.isBreak)
            XCTAssertTrue(signals.isPaused)
            await wait("\(reason) pause") { w.runningJob == nil && w.stops[reason] == 1 }   // noticed at the next look, stopped at the next step
            let kept = job.done
            XCTAssertLessThan(kept, 60)
            try? await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(job.done, kept, "\(reason): nothing new starts while paused")
            XCTAssertTrue(w.pending)
            set(&signals, false)
            await wait("\(reason) resume") { job.remaining == 0 }
            XCTAssertEqual(job.done, 60, "every step ran exactly once")
            XCTAssertEqual(job.discards, 0)
        }
    }

    func testAJobThatCannotWorkIsLeftUntilTheNextPoke() async {
        final class Stuck: IdleJob {
            let name = "stuck", order = 10
            var asked = 0, runs = 0
            func hasWork() async -> Bool { asked += 1; return true }
            func run(stop: IdleStop) async -> Bool { runs += 1; return false }
            func discardProgress() {}
        }
        let w = scheduler()
        let stuck = Stuck()
        let next = FakeJob("next", order: 20, steps: 3)
        w.register(stuck); w.register(next)
        w.poke()
        await wait("next job") { next.remaining == 0 && w.runningJob == nil && !w.pending }
        XCTAssertEqual(stuck.runs, 1, "not spun on")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(stuck.runs, 1)
        w.poke()
        await wait("second try") { stuck.runs == 2 }
    }

    func testASearchThatAskedForTheModelIsServedBeforeTheNotesAndNotByTheEmbeddingBacklog() async {
        let embedder = MemoryEmbedder()
        let model = EmbedderModel(files: ModelFileStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                                  embedder: embedder, observe: false, state: .ready,
                                  defaults: UserDefaults(suiteName: "idle-load-\(UUID().uuidString)")!)
        let load = EmbedderLoadJob(model: model, embedder: embedder)
        XCTAssertGreaterThan(load.order, IdleWork.buildReadOrder)
        XCTAssertLessThan(load.order, 30, "ahead of the notes: a note backlog cannot keep the model from a search")
        XCTAssertLessThan(load.order, 40, "and it is not the embedding backlog job")
        var work = await load.hasWork()
        XCTAssertTrue(work, "not loaded: loading is work")
        model.release(reason: "memory-warning")
        work = await load.hasWork()
        XCTAssertFalse(work, "after a memory warning it stays out until a search asks")
        embedder.wanted.set(true)
        work = await load.hasWork()
        XCTAssertTrue(work, "a search asked for it")

        let w = scheduler()
        let notes = FakeJob("notes", order: 30, steps: 50)
        w.register(notes); w.register(load)
        XCTAssertEqual(w.jobs.map(\.name), ["embedder-load", "notes"])
    }

    func testALoadAskedForDuringALongJobIsServedAtItsNextBoundaryAndTheJobKeepsItsProgress() async {
        final class Load: IdleJob {
            let name = "load", order = 25
            var wanted = false, runs = 0
            var preemptsRunningJob: Bool { true }
            func hasWork() async -> Bool { wanted }
            func run(stop: IdleStop) async -> Bool { runs += 1; wanted = false; return true }
            func discardProgress() {}
        }
        let w = scheduler()
        let notes = FakeJob("notes", order: 30, steps: 400)
        let load = Load()
        w.register(notes); w.register(load)
        w.poke()
        await wait("notes running") { notes.done > 3 }
        let before = notes.done
        load.wanted = true
        await wait("the load ran") { load.runs == 1 }
        XCTAssertLessThan(notes.remaining, 400)
        XCTAssertGreaterThanOrEqual(notes.done, before, "progress kept")
        XCTAssertGreaterThan(notes.remaining, 0, "served before the backlog was over")
        XCTAssertEqual(w.stops["load"], 1)
        await wait("notes go on") { notes.done > before + 3 }
        XCTAssertEqual(w.maxConcurrent, 1)
        w.reset()
    }

    func testLowPowerModeIsObserved() {
        let monitor = PowerMonitor(observe: false, initialSystemValue: false)
        var changes = 0
        monitor.onChange = { changes += 1 }
        XCTAssertFalse(monitor.isLowPower)
        monitor.setSystemValue(true)
        XCTAssertTrue(monitor.isLowPower)
        monitor.setSystemValue(true)
        XCTAssertEqual(changes, 1)
        monitor.setSystemValue(false)
        XCTAssertFalse(monitor.isLowPower)
        XCTAssertEqual(changes, 2)
        monitor.force(true)
        monitor.setSystemValue(false)
        XCTAssertTrue(monitor.isLowPower, "the test override wins until it is cleared")
        monitor.force(nil)
        XCTAssertFalse(monitor.isLowPower)
    }
}
