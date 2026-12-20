import XCTest
@testable import Volocal

/// A02b: barge-in gate, peak-hold levels, word criterion and echo-sourced EOU guard.
final class BargeGateTests: XCTestCase {

    // MARK: PeakHoldRing

    func testPeakHoldKeepsMaxInsideWindowOnly() {
        var r = PeakHoldRing()
        r.record(0.4, at: 100.00)
        r.record(0.9, at: 100.10)
        r.record(0.2, at: 100.30)
        XCTAssertEqual(r.peak(window: 0.35, at: 100.30), 0.9, accuracy: 1e-6)
        XCTAssertEqual(r.peak(window: 0.35, at: 100.60), 0.2, accuracy: 1e-6, "0.9 aged out of a 350 ms window")
        XCTAssertEqual(r.peak(window: 0.35, at: 101.20), 0, "everything aged out")
    }

    func testPeakHoldOverwritesStaleBucketsAfterWrap() {
        var r = PeakHoldRing()
        r.record(0.8, at: 10.0)
        r.record(0.1, at: 10.0 + PeakHoldRing.capacitySeconds)   // same slot, newer bucket
        XCTAssertEqual(r.peak(window: 0.1, at: 10.0 + PeakHoldRing.capacitySeconds), 0.1, accuracy: 1e-6)
    }

    func testAudioLevelsPeaksFollowPublishedValues() {
        let l = AudioLevels()
        let now = 5000.0
        l.publishInput(rms: 0.1, sampleTimeSec: 1, wallSec: now)
        l.publishInput(rms: 0.001, sampleTimeSec: 1.02, wallSec: now + 0.02)
        XCTAssertEqual(l.inputPeak(window: 0.6, at: now + 0.02), AudioLevels.normalized(rms: 0.1), accuracy: 1e-6)
        XCTAssertEqual(l.inputPeak(window: 0.6, at: now + 1.5), 0)
        l.publishOutput(rms: 0.2, wallSec: now)
        XCTAssertEqual(l.outputPeak(window: 0.35, at: now + 0.2), AudioLevels.normalized(rms: 0.2), accuracy: 1e-6)
        XCTAssertEqual(l.outputPeak(window: 0.35, at: now + 0.6), 0)
    }

    // MARK: Word criterion

    func testThreeWordsFireImmediately() {
        var c = SpeechWordCriterion()
        XCTAssertFalse(c.update(words: 1, now: 0))
        XCTAssertTrue(c.update(words: 3, now: 0.01))
    }

    func testTwoWordsNeedToPersistFor150ms() {
        var c = SpeechWordCriterion()
        XCTAssertFalse(c.update(words: 2, now: 1.00))
        XCTAssertFalse(c.update(words: 2, now: 1.10))
        XCTAssertTrue(c.update(words: 2, now: 1.16))
        c.reset()
        XCTAssertFalse(c.update(words: 2, now: 5.0), "reset restarts the 150 ms hold")
        XCTAssertFalse(c.update(words: 1, now: 5.2), "dropping below two words restarts the hold")
        XCTAssertFalse(c.update(words: 2, now: 5.25))
    }

    // MARK: Gate

    private let gate = BargeGate()

    func testThresholdFollowsOutputPeak() {
        XCTAssertEqual(gate.threshold(outputPeak: 0), 0.15, accuracy: 1e-6, "floor when silent")
        XCTAssertEqual(gate.threshold(outputPeak: 0.2), 0.15, accuracy: 1e-6)
        XCTAssertEqual(gate.threshold(outputPeak: 0.8), 0.70, accuracy: 1e-6, "rises with output")
    }

    func testNoAECAlwaysRejects() {
        XCTAssertEqual(gate.evaluate(aecActive: false, now: 100, lastTTSStart: 90, lastRestart: 80, inputPeak: 1, outputPeak: 0), .noAEC)
    }

    func testGraceAfterTTSStartAndAfterRestart() {
        XCTAssertEqual(gate.evaluate(aecActive: true, now: 100.5, lastTTSStart: 100.0, lastRestart: 0, inputPeak: 1, outputPeak: 0.5), .grace)
        XCTAssertNil(gate.evaluate(aecActive: true, now: 101.1, lastTTSStart: 100.0, lastRestart: 0, inputPeak: 1, outputPeak: 0.5))
        XCTAssertEqual(gate.evaluate(aecActive: true, now: 101.1, lastTTSStart: 100.0, lastRestart: 100.5, inputPeak: 1, outputPeak: 0.5), .grace,
                       "a VP toggle/engine restart restarts the grace")
    }

    func testLevelMustBeatFloorAndOutput() {
        // silent mic
        XCTAssertEqual(gate.evaluate(aecActive: true, now: 200, lastTTSStart: 100, lastRestart: 0, inputPeak: 0, outputPeak: 0.7), .level)
        // real user: as loud as the output
        XCTAssertNil(gate.evaluate(aecActive: true, now: 200, lastTTSStart: 100, lastRestart: 0, inputPeak: 0.7, outputPeak: 0.7))
    }

    /// Synthetic echo trace: the speaker plays at 0.7 and the mic hears it 0.3 lower (post-AEC residual) with
    /// the peak-hold lagging; every partial during playback is rejected, then the user speaks over it and passes.
    func testSyntheticEchoTraceIsRejectedAndUserPasses() {
        var out = PeakHoldRing(), inp = PeakHoldRing()
        var rejected = 0
        var t = 1000.0
        let ttsStart = t
        while t < ttsStart + 3 {
            out.record(0.7, at: t)
            inp.record(0.4, at: t + 0.01)
            if t > ttsStart + 1.0 {   // after the grace
                let v = gate.evaluate(aecActive: true, now: t, lastTTSStart: ttsStart, lastRestart: 0,
                                      inputPeak: inp.peak(window: 0.6, at: t), outputPeak: out.peak(window: 0.35, at: t))
                if v == .level { rejected += 1 } else { XCTFail("echo must be rejected by level, got \(String(describing: v))") }
            }
            t += 0.02
        }
        XCTAssertGreaterThan(rejected, 50)
        // The output stops: the peak-hold keeps the threshold up for ~350 ms (the tap leads the speaker).
        let stop = t
        out.record(0.0, at: t)
        let held = gate.evaluate(aecActive: true, now: stop + 0.1, lastTTSStart: ttsStart, lastRestart: 0,
                                 inputPeak: inp.peak(window: 0.6, at: stop + 0.1), outputPeak: out.peak(window: 0.35, at: stop + 0.1))
        XCTAssertEqual(held, .level, "echo tail right after playback end is still rejected")
        // The user speaks over the assistant.
        inp.record(0.75, at: t + 0.2)
        XCTAssertNil(gate.evaluate(aecActive: true, now: t + 0.25, lastTTSStart: ttsStart, lastRestart: 0,
                                   inputPeak: inp.peak(window: 0.6, at: t + 0.25), outputPeak: out.peak(window: 0.35, at: t + 0.25)))
    }

    /// Device finding: the partial arrives ~1 s after the words, so the input window still holds a loud echo
    /// while the output is in a quiet moment. Windows must cover each other.
    func testEchoFromLoudMomentIsNotPassedDuringQuietOutput() {
        let cfg = BargeGateConfig()
        var out = PeakHoldRing(), inp = PeakHoldRing()
        let t = 2000.0
        out.record(0.82, at: t);       inp.record(0.58, at: t + 0.01)   // loud word, echo 0.24 below
        out.record(0.58, at: t + 0.5)                                    // quiet moment
        let now = t + 0.55
        let v = BargeGate(config: cfg).evaluate(aecActive: true, now: now, lastTTSStart: t - 10, lastRestart: 0,
                                                inputPeak: inp.peak(window: cfg.inputWindowMs / 1000, at: now),
                                                outputPeak: out.peak(window: cfg.outputWindowMs / 1000, at: now))
        XCTAssertEqual(v, .level)
        XCTAssertGreaterThanOrEqual(cfg.outputWindowMs, cfg.inputWindowMs + 350)
    }

    // MARK: Echo-sourced EOU (R3-10)

    func testStartedDuringSpeechRules() {
        XCTAssertTrue(EchoGuard.startedDuringSpeech(phase: .speaking, playbackActive: false, msSincePlaybackEnd: nil))
        XCTAssertTrue(EchoGuard.startedDuringSpeech(phase: .listening, playbackActive: true, msSincePlaybackEnd: nil))
        XCTAssertTrue(EchoGuard.startedDuringSpeech(phase: .listening, playbackActive: false, msSincePlaybackEnd: 300))
        XCTAssertFalse(EchoGuard.startedDuringSpeech(phase: .listening, playbackActive: false, msSincePlaybackEnd: 900))
        XCTAssertFalse(EchoGuard.startedDuringSpeech(phase: .listening, playbackActive: false, msSincePlaybackEnd: nil))
    }

    /// The echo's EOU arrives after the pipeline went back to `.listening`: the text is dropped, no user turn.
    func testEchoEOUAfterListeningIsDropped() {
        var tracker = TurnTracker(); tracker.startListening()
        let r = tracker.beginTurn()
        XCTAssertTrue(tracker.segmentQueued(revision: r)); XCTAssertTrue(tracker.segmentStarted(revision: r))
        let ctx = UtteranceContext(startedDuringSpeech: EchoGuard.startedDuringSpeech(phase: tracker.phase, playbackActive: true, msSincePlaybackEnd: nil))
        XCTAssertEqual(tracker.generationEnded(revision: r), nil)
        XCTAssertEqual(tracker.segmentFinished(revision: r), .complete)
        XCTAssertEqual(tracker.phase, .listening)
        XCTAssertEqual(EchoGuard.shouldDrop(ctx, aecActive: true, inputPeak: 0.3, floor: 0.15), .echo)
    }

    func testQuietUserStartingInPostPlaybackTailKeepsTheTurn() {
        var tail = UtteranceContext(startedDuringSpeech: true); tail.tailOnly = true
        // Real user just after playback ended (input above floor): kept. AEC-silent echo (input 0): dropped.
        XCTAssertNil(EchoGuard.shouldDrop(tail, aecActive: true, inputPeak: 0.2, floor: 0.15))
        XCTAssertEqual(EchoGuard.shouldDrop(tail, aecActive: true, inputPeak: 0.0, floor: 0.15), .echo)
        // During playback the level never rescues an utterance that failed the gate.
        XCTAssertEqual(EchoGuard.shouldDrop(UtteranceContext(startedDuringSpeech: true), aecActive: true, inputPeak: 0.9, floor: 0.15), .echo)
    }

    func testGatePassedUtteranceIsKeptAndNoAECNeedsLevel() {
        var ctx = UtteranceContext(startedDuringSpeech: true); ctx.gatePassed = true
        XCTAssertNil(EchoGuard.shouldDrop(ctx, aecActive: true, inputPeak: 0, floor: 0.15))
        XCTAssertNil(EchoGuard.shouldDrop(UtteranceContext(startedDuringSpeech: false), aecActive: true, inputPeak: 0, floor: 0.15))
        XCTAssertNil(EchoGuard.shouldDrop(nil, aecActive: true, inputPeak: 0, floor: 0.15))
        XCTAssertEqual(EchoGuard.shouldDrop(nil, aecActive: false, inputPeak: 0.05, floor: 0.15), .lowInput)
        XCTAssertNil(EchoGuard.shouldDrop(nil, aecActive: false, inputPeak: 0.4, floor: 0.15))
    }

    // MARK: Settings

    func testBargeSettingsRoundTripAndValidate() throws {
        var a = AudioSettings()
        XCTAssertEqual(a.bargeInputFloor, 0.15, accuracy: 1e-9)
        XCTAssertEqual(a.bargeGraceMs, 1000)
        a.bargeMinWords = 4
        let data = try JSONEncoder().encode(a)
        XCTAssertEqual(try JSONDecoder().decode(AudioSettings.self, from: data).bargeMinWords, 4)
        let cfg = a.bargeConfig
        XCTAssertEqual(cfg.minWords, 4)
        XCTAssertEqual(cfg.graceMs, 1000)
    }
}
