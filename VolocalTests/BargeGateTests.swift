import XCTest
@testable import Volocal

/// A02b: barge-in gate, peak-hold levels, word criterion and echo-sourced EOU guard.
// target: sim (pure gate logic: no model, audio hardware, thermal or timing dependency)
final class BargeGateTests: XCTestCase {

    /// The measurement the pipeline uses: each input moment against the output held just before it.
    private func gateLevels(_ inp: PeakHoldRing, _ out: PeakHoldRing, _ cfg: BargeGateConfig, at now: Double) -> (input: Float, output: Float) {
        inp.alignedPeak(against: out, window: cfg.inputWindowMs / 1000, hold: cfg.outputWindowMs / 1000,
                        margin: cfg.margin, floor: cfg.inputFloor, at: now)
    }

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
        XCTAssertEqual(gate.threshold(outputPeak: 0.8), 0.65, accuracy: 1e-6, "rises with output (margin 0.15)")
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
        let cfg = BargeGateConfig()
        var out = PeakHoldRing(), inp = PeakHoldRing()
        var rejected = 0
        var t = 1000.0
        let ttsStart = t
        while t < ttsStart + 3 {
            out.record(0.7, at: t)
            inp.record(0.4, at: t + 0.01)
            if t > ttsStart + 1.0 {   // after the grace
                let v = gate.evaluate(aecActive: true, now: t, lastTTSStart: ttsStart, lastRestart: 0,
                                      inputPeak: gateLevels(inp, out, cfg, at: t).input, outputPeak: gateLevels(inp, out, cfg, at: t).output)
                if v == .level { rejected += 1 } else { XCTFail("echo must be rejected by level, got \(String(describing: v))") }
            }
            t += 0.02
        }
        XCTAssertGreaterThan(rejected, 50)
        // The output stops: the peak-hold keeps the threshold up for ~350 ms (the tap leads the speaker).
        let stop = t
        out.record(0.0, at: t)
        let held = gate.evaluate(aecActive: true, now: stop + 0.1, lastTTSStart: ttsStart, lastRestart: 0,
                                 inputPeak: gateLevels(inp, out, cfg, at: stop + 0.1).input, outputPeak: gateLevels(inp, out, cfg, at: stop + 0.1).output)
        XCTAssertEqual(held, .level, "echo tail right after playback end is still rejected")
        // The user speaks over the assistant.
        inp.record(0.75, at: t + 0.2)
        XCTAssertNil(gate.evaluate(aecActive: true, now: t + 0.25, lastTTSStart: ttsStart, lastRestart: 0,
                                   inputPeak: gateLevels(inp, out, cfg, at: t + 0.25).input, outputPeak: gateLevels(inp, out, cfg, at: t + 0.25).output))
    }

    /// Device finding: the partial arrives ~1 s after the words, so the input window still holds a loud echo
    /// while the output is in a quiet moment. The echo is judged against the output of ITS moment, not the latest.
    func testEchoFromLoudMomentIsNotPassedDuringQuietOutput() {
        let cfg = BargeGateConfig()
        var out = PeakHoldRing(), inp = PeakHoldRing()
        let t = 2000.0
        out.record(0.82, at: t);       inp.record(0.58, at: t + 0.01)   // loud word, echo 0.24 below
        out.record(0.58, at: t + 0.5)                                    // quiet moment
        let now = t + 0.55
        let v = BargeGate(config: cfg).evaluate(aecActive: true, now: now, lastTTSStart: t - 10, lastRestart: 0,
                                                inputPeak: gateLevels(inp, out, cfg, at: now).input,
                                                outputPeak: gateLevels(inp, out, cfg, at: now).output)
        XCTAssertEqual(v, .level)
        // R3-17 values
        XCTAssertEqual(cfg.outputWindowMs, 350)
        XCTAssertEqual(cfg.margin, 0.15)
    }

    /// A user who speaks in a quiet moment of the output and whose partial arrives ~0.5 s later passes; the same
    /// loudness heard while the output was loud at that moment does not.
    func testLateLoudInputPassesOnlyAgainstItsOwnMomentOfOutput() {
        let cfg = BargeGateConfig()
        let gate = BargeGate(config: cfg)
        var out = PeakHoldRing(), inp = PeakHoldRing()
        let t = 3000.0
        out.record(0.80, at: t)               // loud syllable
        out.record(0.10, at: t + 0.6)         // pause: output nearly silent for the next stretch
        inp.record(0.45, at: t + 0.05)        // echo-like level while the output was loud: below 0.80 - 0.15
        inp.record(0.45, at: t + 0.7)         // the user, speaking in the pause
        let now = t + 1.0                     // the partial lands now
        let v = gate.evaluate(aecActive: true, now: now, lastTTSStart: t - 10, lastRestart: 0,
                              inputPeak: gateLevels(inp, out, cfg, at: now).input, outputPeak: gateLevels(inp, out, cfg, at: now).output)
        XCTAssertNil(v, "speech in the pause passes")
        var echoOnly = PeakHoldRing()
        echoOnly.record(0.45, at: t + 0.05)
        let e = gate.evaluate(aecActive: true, now: t + 0.5, lastTTSStart: t - 10, lastRestart: 0,
                              inputPeak: gateLevels(echoOnly, out, cfg, at: t + 0.5).input, outputPeak: gateLevels(echoOnly, out, cfg, at: t + 0.5).output)
        XCTAssertEqual(e, .level, "the same level against the loud output of its own moment is rejected")
    }

    /// A modulated (syllable-like) output with an echo 12 dB down (0.24 on the dB map) that arrives 200 ms late:
    /// no partial evaluated anywhere in the trace may pass the level rule with the product defaults.
    func testDelayedModulatedEchoNeverPassesWithDefaults() {
        let cfg = BargeGateConfig()
        let gate = BargeGate(config: cfg)
        var out = PeakHoldRing(), inp = PeakHoldRing()
        func level(_ t: Double) -> Float { Float(0.62 + 0.24 * sin(2 * .pi * 3.7 * t) * sin(2 * .pi * 0.9 * t + 1)) }
        let t0 = 5000.0
        var passes = 0, evaluated = 0
        var t = 0.0
        while t < 20 {
            out.record(level(t), at: t0 + t)
            inp.record(max(level(t - 0.2) - 0.24, 0), at: t0 + t)
            if t > 1.5 && Int(t * 1000) % 40 == 0 {
                evaluated += 1
                let now = t0 + t
                if gate.evaluate(aecActive: true, now: now, lastTTSStart: t0, lastRestart: 0,
                                 inputPeak: gateLevels(inp, out, cfg, at: now).input,
                                 outputPeak: gateLevels(inp, out, cfg, at: now).output) == nil { passes += 1 }
            }
            t += 0.005
        }
        XCTAssertGreaterThan(evaluated, 200)
        XCTAssertEqual(passes, 0)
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

    /// The device failure: a loud echo of the story cleared the level gate between sentences and cut the reply.
    /// Generation ends (the visible reply is cleared) while the last sentences are still playing: their echo is still own words.
    func testOwnWordsStillDetectedAfterGenerationEndsWhileSpeechContinues() {
        var reply = TurnReply()
        var currentResponse = ""
        for t in ["The keeper stood on the jagged rocks. ", "He watched the darkness swallow the horizon."] { reply.append(t); currentResponse += t }
        currentResponse = ""   // generation finished: VoicePipeline clears the bubble text
        XCTAssertTrue(currentResponse.isEmpty)
        XCTAssertTrue(reply.isOwnWords("he watched the darkness swallow"))
        XCTAssertFalse(reply.isOwnWords("stop wait tell me about the moon"))
        reply.reset()
        XCTAssertFalse(reply.isOwnWords("he watched the darkness swallow"))
    }

    func testJudgedWindowStartsOneOutputHoldAfterTheReplyBegan() {
        XCTAssertEqual(BargeGate.judgedWindow(8, now: 103, anchor: 100, hold: 0.35), 2.65, accuracy: 1e-9)
        XCTAssertEqual(BargeGate.judgedWindow(0.8, now: 103, anchor: 100, hold: 0.35), 0.8, accuracy: 1e-9)
        XCTAssertEqual(BargeGate.judgedWindow(8, now: 100.2, anchor: 100, hold: 0.35), 0.05, accuracy: 1e-9)
        XCTAssertEqual(BargeGate.judgedWindow(8, now: 103, anchor: 0, hold: 0.35), 8)
        // A voice 0.5 s after the reply began, judged once the 1 s grace is over (1.2 s in): still inside the window.
        XCTAssertGreaterThan(BargeGate.judgedWindow(8, now: 101.2, anchor: 100, hold: 0.35), 0.7)
    }

    func testOwnWordsEchoIsNotAnInterruption() {
        let reply = "The storm outside was a wild, roaring beast of grey and green. Elliot stood on the high stone steps."
        XCTAssertTrue(EchoGuard.isOwnWords("elliot stood on the high", spoken: reply))
        XCTAssertTrue(EchoGuard.isOwnWords("a wild roaring beast", spoken: reply))
        XCTAssertFalse(EchoGuard.isOwnWords("stop wait tell me about the moon", spoken: reply))
        XCTAssertFalse(EchoGuard.isOwnWords("the storm", spoken: reply), "under 3 words is never judged")
        XCTAssertFalse(EchoGuard.isOwnWords("stop the storm", spoken: ""))
    }

    // MARK: Near-end speech (ducking)

    private func ring(_ pairs: [(Double, Float)]) -> PeakHoldRing {
        var r = PeakHoldRing(); for (t, v) in pairs { r.record(v, at: t) }; return r
    }

    func testAlignedRunSeparatesEchoFromNearEnd() {
        var out = PeakHoldRing(), echo = PeakHoldRing(), voice = PeakHoldRing()
        for i in 0..<40 {
            let t = 200.0 + Double(i) * 0.025
            out.record(0.9, at: t); echo.record(0.62, at: t); voice.record(0.85, at: t)
        }
        let cfg = BargeGateConfig()
        let e = echo.alignedRun(against: out, window: cfg.nearEndMs / 1000, hold: cfg.outputWindowMs / 1000, margin: cfg.margin, floor: cfg.inputFloor, at: 200.95)
        let v = voice.alignedRun(against: out, window: cfg.nearEndMs / 1000, hold: cfg.outputWindowMs / 1000, margin: cfg.margin, floor: cfg.inputFloor, at: 200.95)
        XCTAssertEqual(e.above, 0, "residual echo 0.62 stays under output 0.9 - margin 0.15")
        XCTAssertFalse(NearEndDetector.isNearEnd(above: e.above, buckets: e.buckets))
        XCTAssertTrue(NearEndDetector.isNearEnd(above: v.above, buckets: v.buckets), "a voice at 0.85 clears it")
    }

    /// The mic is silent under playback (cancelled echo), then a voice arrives at 0.8: it must be noticed 50 ms in, so the
    /// playback is ducked before the first word has gone by; one 25 ms spike is not speech.
    func testVoiceOverSilentCancelledEchoIsNoticedAfter50ms() {
        let cfg = BargeGateConfig()
        XCTAssertEqual(cfg.nearEndMs, 50)
        var out = PeakHoldRing(), mic = PeakHoldRing(), spike = PeakHoldRing()
        for i in 0..<80 {
            let t = 300.0 + Double(i) * 0.025
            out.record(0.9, at: t)
            mic.record(i >= 60 ? 0.8 : 0, at: t)       // voice from 301.5
            spike.record(i == 60 ? 0.8 : 0, at: t)
        }
        func near(_ r: PeakHoldRing, _ now: Double) -> Bool {
            let run = r.alignedRun(against: out, window: cfg.nearEndMs / 1000, hold: cfg.outputWindowMs / 1000, margin: cfg.margin, floor: cfg.inputFloor, at: now)
            return NearEndDetector.isNearEnd(above: run.above, buckets: run.buckets)
        }
        XCTAssertFalse(near(mic, 301.5), "first bucket only")
        XCTAssertTrue(near(mic, 301.55), "two buckets in: ducked")
        XCTAssertFalse(near(spike, 301.55), "a single 25 ms spike is not speech")
        XCTAssertFalse(near(spike, 301.6))
    }

    func testEchoReturnLowersTheGateToTheMeasuredEchoAndRaisesItForALeak() {
        var est = EchoReturnEstimator(); let cfg = BargeGateConfig()
        XCTAssertNil(est.value)
        XCTAssertEqual(est.gateMargin(cfg.margin), cfg.margin, "no measurement: the configured margin")
        est.record(bucket: 0, input: 0, output: 0.1)
        est.record(bucket: 1, input: 0, output: 0.9); est.record(bucket: 1, input: 0.9, output: 0.9)
        XCTAssertNil(est.value, "quiet output and a repeated bucket are not samples")
        // Cancelled echo: the mic stays silent under 0.9 output. The gate drops to margin above that.
        for b in 2..<60 { est.record(bucket: b, input: 0, output: 0.9) }
        XCTAssertEqual(est.value!, -0.9, accuracy: 0.02)
        var gate = BargeGate(config: cfg); gate.config.margin = est.gateMargin(cfg.margin)
        XCTAssertEqual(gate.threshold(outputPeak: 0.9), cfg.inputFloor, accuracy: 0.03)
        XCTAssertNil(gate.evaluate(aecActive: true, now: 100, lastTTSStart: 90, lastRestart: 0, inputPeak: 0.6, outputPeak: 0.9),
                     "a voice at 0.6 over 0.9 playback interrupts once the echo is known to be cancelled")
        // 500 ms of that voice does not move the estimate.
        for b in 60..<80 { est.record(bucket: b, input: 0.7, output: 0.9) }
        XCTAssertEqual(est.value!, -0.9, accuracy: 0.02)
        // A leaking echo 0.1 under the output: the gate rises above it.
        var leak = EchoReturnEstimator()
        for b in 0..<60 { leak.record(bucket: b, input: 0.8, output: 0.9) }
        gate.config.margin = leak.gateMargin(cfg.margin)
        XCTAssertEqual(gate.threshold(outputPeak: 0.9), 0.95, accuracy: 0.02)
        XCTAssertEqual(gate.evaluate(aecActive: true, now: 100, lastTTSStart: 90, lastRestart: 0, inputPeak: 0.8, outputPeak: 0.9), .level)
    }

    func testDetectorDucksOnceHoldsWhileSpeakingAndRestoresAfterHold() {
        var d = NearEndDetector(); let cfg = BargeGateConfig()
        XCTAssertEqual(d.update(above: 1, buckets: 7, now: 10, config: cfg), .none, "a blip is not speech")
        XCTAssertEqual(d.update(above: 6, buckets: 7, now: 10.1, config: cfg), .duck)
        XCTAssertEqual(d.onsetAt!, 10.1 - cfg.nearEndMs / 1000, accuracy: 1e-9, "the onset is the start of the detection span")
        XCTAssertEqual(d.update(above: 7, buckets: 7, now: 10.5, config: cfg), .none, "already ducked")
        XCTAssertEqual(d.update(above: 0, buckets: 7, now: 11.4, config: cfg), .none, "inside the hold")
        XCTAssertEqual(d.update(above: 0, buckets: 7, now: 11.8, config: cfg), .restore, "1.2 s after the last near-end sample")
        XCTAssertFalse(d.ducked)
        XCTAssertEqual(d.update(above: 6, buckets: 7, now: 12, config: cfg), .duck, "a later voice ducks again")
    }

    func testDetectorGivesUpOnAnEpisodeNobodyConfirmed() {
        var d = NearEndDetector(); let cfg = BargeGateConfig()
        XCTAssertEqual(d.update(above: 6, buckets: 7, now: 10, config: cfg), .duck)
        XCTAssertEqual(d.update(above: 7, buckets: 7, now: 12.4, config: cfg), .none, "still inside duckMaxMs")
        XCTAssertEqual(d.update(above: 7, buckets: 7, now: 12.5, config: cfg), .expire, "an echo that stays above is not a voice")
        XCTAssertFalse(d.ducked)
    }

    @MainActor func testEchoPrefixRestartsTheWordCriterion() {
        let stt = STTManager()
        var asked = 0
        stt.onSpeechDetected = { asked += 1; return false }
        stt.handlePartial("the keeper of the old", now: 1)
        XCTAssertEqual(asked, 1)
        stt.partialResult = "the keeper of the old"
        stt.markEchoPrefix()
        stt.retrySpeechDetected()
        XCTAssertEqual(asked, 1, "the rejected words are echo now: nothing is pending")
        stt.handlePartial("the keeper of the old lighthouse", now: 1.3)
        XCTAssertEqual(asked, 1, "one word since the onset")
        stt.handlePartial("the keeper of the old lighthouse stop wait tell", now: 1.6)
        XCTAssertEqual(asked, 2)
    }

    func testStripRemovesEchoPrefixWords() {
        XCTAssertEqual(STTManager.strip("it begins to rumble stop wait tell me", prefix: "it begins to rumble"), "stop wait tell me")
        XCTAssertEqual(STTManager.strip("It Begins", prefix: "it begins"), "")
        XCTAssertEqual(STTManager.strip("stop wait", prefix: ""), "stop wait")
        XCTAssertEqual(STTManager.strip("the sea roars stop", prefix: "the sea calms"), "roars stop", "a revised word ends the shared prefix")
    }
}
