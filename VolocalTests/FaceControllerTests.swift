import XCTest
@testable import Volocal

/// F03: FaceController (phases, blinker, saccades, levels, sleepy, reactions). Deterministic: injected clock + seeded RNG.
// target: sim
@MainActor
final class FaceControllerTests: XCTestCase {
    private final class Time { var t = 1000.0 }

    private func make(sleepAfter: Double = 0) -> (FaceController, Time) {
        let time = Time()
        var clock = FaceClock()
        clock.wall = { time.t }
        let c = FaceController(clock: clock, seed: 7)
        c.sleepAfter = sleepAfter
        return (c, time)
    }

    /// Advances `seconds` at 60 fps; `each` runs after every frame.
    private func run(_ c: FaceController, _ time: Time, _ seconds: Double, each: (() -> Void)? = nil) {
        let n = Int(seconds * 60)
        for _ in 0..<n { time.t += 1.0 / 60; _ = c.tick(now: time.t); each?() }
    }

    func testBlinkIntervalsAreWithinRange() {
        let (c, time) = make()
        var gaps = [Double](), seen = 0
        run(c, time, 120) {
            if c.blinkCount != seen { seen = c.blinkCount; gaps.append(c.lastBlinkGap) }
        }
        XCTAssertGreaterThan(gaps.count, 15)
        for g in gaps.dropFirst() { XCTAssertTrue(g >= 3.5 - 0.03 && g <= 6.5 + 0.03, "blink gap \(g)") }
    }

    func testSaccadesStayInBoundsAndMove() {
        let (c, time) = make()
        var maxX: Float = 0, maxY: Float = 0, distinct = Set<Float>()
        run(c, time, 60) {
            maxX = max(maxX, abs(c.saccade.x)); maxY = max(maxY, abs(c.saccade.y)); distinct.insert((c.saccade.x * 100).rounded())
        }
        XCTAssertLessThanOrEqual(maxX, FaceController.saccadeMaxX + 0.001)
        XCTAssertLessThanOrEqual(maxY, FaceController.saccadeMaxY + 0.001)
        XCTAssertGreaterThan(distinct.count, 5, "gaze actually jumps")
    }

    func testInterruptedBlinkReturnsToListeningQuickly() {
        let (c, time) = make()
        c.pipelineState(.speaking)
        run(c, time, 0.2)
        let t0 = time.t
        c.interrupted(bargeIn: true)
        XCTAssertEqual(c.phase, .interrupted)
        var back: Double?
        run(c, time, 0.5) { if back == nil, c.phase == .listening { back = time.t - t0 } }
        let ms = try! XCTUnwrap(back)
        XCTAssertLessThanOrEqual(ms, 0.4)
        XCTAssertGreaterThanOrEqual(ms, FaceController.interruptedSec - 0.02)
    }

    func testBargeInWincesAndEOUNods() {
        let (c, time) = make()
        c.pipelineState(.listening); run(c, time, 0.1)
        c.pipelineState(.thinking)
        XCTAssertEqual(c.reactionStates().first?["name"] as? String, "nod")
        run(c, time, 1)
        c.interrupted(bargeIn: true)
        XCTAssertTrue(c.reactionStates().contains { $0["name"] as? String == "wince" })
        let (d, _) = make()
        d.interrupted(bargeIn: false)
        XCTAssertTrue(d.reactionStates().isEmpty, "only a barge-in winces")
    }

    func testSurprisingMoodsFireDoubleTakeOnce() {
        for m in [Mood.surprised, .amazed, .scared] {
            let (c, time) = make()
            c.apply(mood: m, intensity: 2)
            run(c, time, 0.05)
            XCTAssertTrue(c.reactionStates().contains { $0["name"] as? String == "doubleTake" }, "\(m)")
            c.apply(mood: m, intensity: 3)   // same mood: no second one
            XCTAssertEqual(c.reactions.count, 1)
        }
        let (c, _) = make()
        c.apply(mood: .happy, intensity: 2)
        XCTAssertEqual(c.reactions.count, 0)
    }

    func testSleepyAfterThresholdAndWakesOnInput() {
        let (c, time) = make(sleepAfter: 5)
        c.pipelineState(.listening)
        run(c, time, 4.5)
        XCTAssertNotEqual(c.phase, .sleepy)
        run(c, time, 3)
        XCTAssertEqual(c.phase, .sleepy)
        XCTAssertGreaterThan(c.current.upperLid, 0.4)
        XCTAssertGreaterThan(c.current.zzz, 0.1)
        var input: Float = 0.8
        c.levelSource = { (input, 0) }
        run(c, time, 0.2)
        XCTAssertEqual(c.phase, .listening, "input wakes the face")
        input = 0
        run(c, time, 3)
        XCTAssertLessThan(c.current.upperLid, 0.1)
    }

    func testSleepyOffNeverSleeps() {
        let (c, time) = make(sleepAfter: 0)
        run(c, time, 200)
        XCTAssertNotEqual(c.phase, .sleepy)
    }

    func testLevelSmoothingAttackAndRelease() {
        let (c, time) = make()
        var lvl: Float = 1
        c.levelSource = { (lvl, lvl) }
        run(c, time, 0.04)   // one attack time constant: ~63%
        XCTAssertEqual(c.inLevel, 0.632, accuracy: 0.08)
        run(c, time, 1)
        XCTAssertGreaterThan(c.inLevel, 0.99)
        lvl = 0
        run(c, time, 0.2)    // one release time constant: ~37% left
        XCTAssertEqual(c.inLevel, 0.368, accuracy: 0.08)
    }

    func testSpeakerLevelOpensMouth() {
        let (c, time) = make()
        c.levelSource = { (0, 0.8) }
        run(c, time, 0.5)
        XCTAssertGreaterThan(c.output.mouthOpen, 0.5)
    }

    func testNoMoodSticksAfterNeutral() {
        let (c, time) = make()
        c.apply(mood: .angry, intensity: 3)
        run(c, time, 1)
        XCTAssertGreaterThan(c.current.maxAbsDifference(.neutral), 0.2)
        c.apply(mood: .neutral, intensity: 2)
        run(c, time, 2)
        XCTAssertLessThan(c.current.maxAbsDifference(.neutral), 0.02)
    }

    func testMoodRelaxesAfterTheReply() {
        let (c, time) = make()
        c.pipelineState(.speaking)
        c.apply(mood: .happy, intensity: 2)
        c.pipelineState(.listening)
        run(c, time, FaceController.relaxAfter + 0.5)
        XCTAssertEqual(c.mood, .neutral)
    }

    func testMidTurnMoodChangeCrossFadesWithoutJumps() {
        let (c, time) = make()
        c.apply(mood: .happy, intensity: 3)
        run(c, time, 0.12)
        c.apply(mood: .sad, intensity: 3)
        let span = Mood.happy.expression(intensity: 3).maxAbsDifference(Mood.sad.expression(intensity: 3))
        var prev = c.current, worst: Float = 0
        run(c, time, 0.6) { worst = max(worst, c.current.maxAbsDifference(prev)); prev = c.current }
        // A critically damped spring never moves more than ~omega*span/e per second: no snap to the new mood.
        XCTAssertLessThan(worst, 0.25 * span, "no frame-to-frame jump while crossing")
        XCTAssertLessThan(c.current.maxAbsDifference(c.layeredTarget), 0.15)
    }

    func testThinkingPhaseLooksUp() {
        let (c, time) = make()
        c.force(phase: .thinking, hold: 3)
        run(c, time, 1)
        XCTAssertLessThan(c.current.gazeY, -0.2)
        run(c, time, 2.5)   // the hold ends: back to the pipeline phase (idle)
        XCTAssertEqual(c.phase, .idle)
    }

    func testFrozenClockIsRepeatable() {
        let (a, ta) = make(), (b, tb) = make()
        for (c, t) in [(a, ta), (b, tb)] {
            c.apply(mood: .love, intensity: 3)
            c.frozenNow = 5000
            _ = c.tick(now: t.t)
            for _ in 0..<30 { t.t += 0.5; _ = c.tick(now: t.t) }
        }
        XCTAssertEqual(a.output, b.output)
        XCTAssertEqual(a.blinkCount, 0)
    }

    func testReactionRingDropsOldestAndNeverGrows() {
        var r = ReactionRing()
        for (i, k) in [FaceReaction.blink, .nod, .wince, .doubleTake, .blink, .nod].enumerated() { r.trigger(k, at: Double(i)) }
        XCTAssertEqual(r.count, ReactionRing.capacity)
        XCTAssertEqual(r.slot(0).start, 2, "the two oldest were dropped")
        XCTAssertEqual(r.slot(3).start, 5)
        r.prune(now: 5.1)   // only nod(5) still running; wince(2), doubleTake(3), blink(4) finished
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r.slot(0).start, 5)
        r.prune(now: 100)
        XCTAssertEqual(r.count, 0)
    }

    func testEveryReactionChangesTheFace() {
        for k in FaceReaction.allCases {
            var p = ExpressionParams.neutral
            let before = p
            k.apply(k.envelope(k == .doubleTake ? 0.25 : 0.5), to: &p)
            XCTAssertGreaterThan(p.maxAbsDifference(before), 0.05, "\(k)")
        }
    }

    func testPhasePoses() {
        let n = ExpressionParams.neutral
        XCTAssertLessThan(FaceController.layer(n, phase: .thinking, sleepW: 0).gazeY, -0.3)
        XCTAssertGreaterThan(FaceController.layer(n, phase: .listening, sleepW: 0).eyeH, n.eyeH)
        XCTAssertEqual(FaceController.layer(n, phase: .idle, sleepW: 0), n)
        let s = FaceController.layer(n, phase: .sleepy, sleepW: 1)
        XCTAssertGreaterThan(s.upperLid, 0.4); XCTAssertGreaterThan(s.zzz, 0.5)
        XCTAssertEqual(PipelinePhase(word: "processing"), .thinking)
        XCTAssertEqual(PipelinePhase(.interrupted), .listening)
    }
}
