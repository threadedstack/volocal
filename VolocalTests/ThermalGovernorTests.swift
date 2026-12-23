import SwiftUI
import XCTest
import AVFoundation
import os
@testable import Volocal

// target: sim (pure policy/gate logic with fakes; no model, audio, lock or performance dependency)
@MainActor
final class ThermalGovernorTests: XCTestCase {
    private func governor() -> ThermalGovernor {
        ThermalGovernor(observe: false, initialSystemLevel: .nominal)   // the real device may be hot
    }

    // MARK: policy table

    func testPolicyTableMatchesPlan() {
        let n = ThermalPolicy.policy(for: .nominal), f = ThermalPolicy.policy(for: .fair)
        let s = ThermalPolicy.policy(for: .serious), c = ThermalPolicy.policy(for: .critical)
        XCTAssertEqual([n.faceFPS, f.faceFPS, s.faceFPS, c.faceFPS], [60, 30, 20, 15])
        XCTAssertEqual([n.glow, f.glow, s.glow, c.glow], [.full, .simplified, .simplified, .off])
        XCTAssertNil(n.maxTokensCap); XCTAssertNil(f.maxTokensCap)
        XCTAssertEqual(s.maxTokensCap, 96); XCTAssertEqual(c.maxTokensCap, 48)
        XCTAssertEqual([n.llmThreads, f.llmThreads, s.llmThreads, c.llmThreads], [nil, nil, 1, 1])
        XCTAssertEqual([n.serializeTTSAndLLM, f.serializeTTSAndLLM, s.serializeTTSAndLLM, c.serializeTTSAndLLM], [false, false, true, true])
        XCTAssertEqual([n.vadGateSTT, f.vadGateSTT, s.vadGateSTT, c.vadGateSTT], [false, false, true, true])
        XCTAssertEqual([n.showGlyph, f.showGlyph, s.showGlyph, c.showGlyph], [false, false, true, true])
        XCTAssertEqual(n.interTurnCooldownMs, 0); XCTAssertGreaterThan(s.interTurnCooldownMs, 0)
        XCTAssertGreaterThan(c.interTurnCooldownMs, s.interTurnCooldownMs)
    }

    func testPolicyIsMonotonicAcrossLevels() {
        let ps = ThermalLevel.allCases.map { ThermalPolicy.policy(for: $0) }
        for (a, b) in zip(ps, ps.dropFirst()) {
            XCTAssertLessThanOrEqual(b.faceFPS, a.faceFPS)
            XCTAssertLessThanOrEqual(b.maxTokensCap ?? .max, a.maxTokensCap ?? .max)
            XCTAssertGreaterThanOrEqual(b.interTurnCooldownMs, a.interTurnCooldownMs)
        }
    }

    func testIdleAndSleepyFacePhasesAre15To30FpsAndCappedByLevel() {
        let n = ThermalPolicy.policy(for: .nominal)
        XCTAssertEqual(n.faceFPS(for: .active), 60)
        XCTAssertTrue((15...30).contains(n.faceFPS(for: .idle)))
        XCTAssertTrue((15...30).contains(n.faceFPS(for: .sleepy)))
        let c = ThermalPolicy.policy(for: .critical)
        XCTAssertEqual(c.faceFPS(for: .idle), 15); XCTAssertEqual(c.faceFPS(for: .sleepy), 15)
        XCTAssertEqual(ThermalPolicy.policy(for: .serious).faceFPS(for: .idle), 20)
        XCTAssertEqual(c.faceInterval(for: .active), 1.0 / 15.0, accuracy: 1e-9)
    }

    func testNctxIsNeverALever() {
        for l in ThermalLevel.allCases { XCTAssertEqual(ThermalPolicy.policy(for: l).json["nctxChanged"] as? Bool, false) }
    }

    func testThermalStateMapping() {
        XCTAssertEqual(ThermalLevel(.nominal), .nominal); XCTAssertEqual(ThermalLevel(.fair), .fair)
        XCTAssertEqual(ThermalLevel(.serious), .serious); XCTAssertEqual(ThermalLevel(.critical), .critical)
        XCTAssertEqual(ThermalLevel(label: "Serious"), .serious); XCTAssertNil(ThermalLevel(label: "hot"))
    }

    // MARK: governor

    func testSystemLevelDrivesPolicyAndForceOverridesIt() {
        let g = governor()
        XCTAssertEqual(g.level, .nominal)
        g.setSystemLevel(.fair)
        XCTAssertEqual(g.policy.faceFPS, 30)
        g.force(.serious)
        XCTAssertEqual(g.level, .serious); XCTAssertEqual(g.policy.faceFPS, 20)
        g.setSystemLevel(.nominal)               // the real state moves while forced: no effect
        XCTAssertEqual(g.level, .serious)
        g.force(nil)
        XCTAssertEqual(g.level, .nominal)
    }

    func testDisabledGovernorReleasesEveryLever() {
        let g = governor()
        g.force(.critical); g.setEnabled(false)
        XCTAssertEqual(g.level, .nominal); XCTAssertEqual(g.policy, .policy(for: .nominal))
        XCTAssertEqual(g.systemLevel, .nominal)
        g.setEnabled(true)
        XCTAssertEqual(g.level, .critical)
    }

    func testTransitionsAreRecordedOncePerChange() {
        let g = governor()
        let base = g.transitions.count
        g.force(.serious); g.force(.serious); g.force(.critical); g.force(nil)
        XCTAssertEqual(g.transitions.suffix(from: base).map(\.state), ["serious", "critical", "nominal"])
        XCTAssertEqual(g.transitions.last?.fps, 60)
    }

    func testReplyCapOnlyShortensAndLeavesOtherSamplingAlone() {
        let g = governor()
        var p = SamplingParams.voiceDefault; p.maxTokens = 160
        XCTAssertEqual(g.limited(p).maxTokens, 160)
        g.force(.serious)
        XCTAssertEqual(g.limited(p).maxTokens, 96)
        g.force(.critical)
        XCTAssertEqual(g.limited(p).maxTokens, 48)
        XCTAssertEqual(g.limited(p).temperature, p.temperature)
        p.maxTokens = 30
        XCTAssertEqual(g.limited(p).maxTokens, 30)       // never lengthens a shorter user setting
    }

    func testCooldownRemaining() {
        let g = governor()
        XCTAssertEqual(g.cooldownRemainingMs(sinceTurnEndMs: 10), 0)
        g.force(.serious)
        XCTAssertEqual(g.cooldownRemainingMs(sinceTurnEndMs: nil), 0)
        XCTAssertEqual(g.cooldownRemainingMs(sinceTurnEndMs: 500), 1000)
        XCTAssertEqual(g.cooldownRemainingMs(sinceTurnEndMs: 5000), 0)
    }

    func testVADGateFlagFollowsPolicyAndForce() {
        let g = governor()
        XCTAssertFalse(g.vadGateFlag.value)
        g.force(.serious); XCTAssertTrue(g.vadGateFlag.value)
        g.force(nil); XCTAssertFalse(g.vadGateFlag.value)
        g.forceVADGate(true); XCTAssertTrue(g.vadGateFlag.value)
        g.forceVADGate(false); g.force(.critical); XCTAssertFalse(g.vadGateFlag.value)
        g.forceVADGate(nil); XCTAssertTrue(g.vadGateFlag.value)
    }

    func testVADGateOnlyAppliesWhileAECIsActive() {
        let wanted = AtomicFlag(), aec = AtomicFlag()
        let c = VADGateControl(flag: wanted, aecFlag: aec)
        c.setEnabled(true)
        XCTAssertTrue(c.wanted); XCTAssertFalse(c.enabled, "no echo canceller: every chunk goes to the ASR")
        aec.set(true)
        XCTAssertTrue(c.enabled)
        c.setEnabled(false)
        XCTAssertFalse(c.enabled)
        XCTAssertTrue(VADGateControl(flag: AtomicFlag()).aecActive, "no flag wired: not blocked")
    }

    // MARK: VAD gate

    private typealias Gate = EnergyVADGate<Int>

    func testGateStaysClosedOnNoiseAndSkipsChunks() {
        var gate = Gate()
        for i in 0..<50 { XCTAssertTrue(gate.feed(i, rms: 0.001, durationSec: 0.08).forward.isEmpty) }
        XCTAssertFalse(gate.isOpen)
    }

    func testGateOpensOnSpeechWithResetAndPreRoll() {
        var gate = Gate()
        for i in 0..<10 { _ = gate.feed(i, rms: 0.001, durationSec: 0.08) }
        let out = gate.feed(99, rms: 0.05, durationSec: 0.08)
        XCTAssertTrue(out.reset); XCTAssertTrue(gate.isOpen)
        XCTAssertEqual(out.forward.last, 99)
        let preRoll = Double(out.forward.count - 1) * 0.08
        XCTAssertGreaterThanOrEqual(preRoll, 0.24); XCTAssertLessThanOrEqual(preRoll, 0.32 + 1e-9)   // about 300 ms
        XCTAssertEqual(Array(out.forward.dropLast()), Array((10 - (out.forward.count - 1))..<10))      // the newest chunks, in order
    }

    func testGateForwardsDuringHangoverThenClosesAfterQuiet() {
        var gate = Gate()
        _ = gate.feed(0, rms: 0.05, durationSec: 0.08)
        var forwarded = 0
        for i in 1...10 { forwarded += gate.feed(i, rms: 0.001, durationSec: 0.08).forward.count }   // 0.8 s quiet
        XCTAssertEqual(forwarded, 10); XCTAssertTrue(gate.isOpen)
        for i in 11...40 { _ = gate.feed(i, rms: 0.001, durationSec: 0.08) }                         // past 2.5 s
        XCTAssertFalse(gate.isOpen)
        XCTAssertTrue(gate.feed(41, rms: 0.001, durationSec: 0.08).forward.isEmpty)
    }

    func testGateSpeechResetsHangoverAndTracksNoiseFloor() {
        var gate = Gate()
        _ = gate.feed(0, rms: 0.05, durationSec: 0.08)
        for i in 1...100 { XCTAssertFalse(gate.feed(i, rms: i % 5 == 0 ? 0.05 : 0.001, durationSec: 0.08).forward.isEmpty) }
        XCTAssertTrue(gate.isOpen)
        var noisy = Gate()
        for i in 0..<200 { _ = noisy.feed(i, rms: 0.003, durationSec: 0.08) }   // noisier room: floor adapts upward
        XCTAssertGreaterThan(noisy.openThreshold, 0.008)
    }

    func testGateDutyCycleUnderIdleNoiseIsUnder25Percent() {
        let control = VADGateControl(flag: AtomicFlag()); control.setEnabled(true)
        var gate = Gate()
        for i in 0..<1000 {
            let speech = (i % 250) < 10            // one 0.8 s utterance every 20 s, room noise otherwise
            let out = gate.feed(i, rms: speech ? 0.05 : 0.001, durationSec: 0.08)
            control.note(gated: true, processed: out.forward.isEmpty ? 0 : 1, opened: out.reset)
        }
        XCTAssertLessThan(control.stats.dutyCycle, 0.25)
        XCTAssertEqual(control.stats.opens, 4)
    }

    // MARK: ASR loop integration

    private final class RecordingASR: AsrProcessing, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var processed = 0
        private(set) var resets = 0
        func process(_ buffer: AVAudioPCMBuffer) async throws { lock.lock(); processed += 1; lock.unlock() }
        func reset() async { lock.lock(); resets += 1; lock.unlock() }
    }

    private func buffer(level: Float) -> PooledAudio {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 1280)!
        b.frameLength = 1280
        for i in 0..<1280 { b.floatChannelData![0][i] = (i % 2 == 0 ? level : -level) }
        return PooledAudio(b)
    }

    func testASRLoopSkipsQuietChunksWhenGatedAndFeedsEverythingWhenNot() async {
        for gated in [false, true] {
            let asr = RecordingASR()
            let vad = VADGateControl(flag: AtomicFlag()); vad.setEnabled(gated)
            let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
            for _ in 0..<40 { cont.yield(buffer(level: 0.001)) }
            cont.finish()
            await ASRLoop.run(stream: stream, asr: asr, control: ASRResetControl(), vad: vad)
            if gated { XCTAssertEqual(asr.processed, 0); XCTAssertEqual(vad.stats.gatedChunks, 40); XCTAssertEqual(vad.stats.dutyCycle, 0) }
            else { XCTAssertEqual(asr.processed, 40); XCTAssertEqual(vad.stats.ungatedChunks, 40) }
        }
    }

    func testASRLoopOpensOnSpeechResetsAndReplaysPreRoll() async {
        let asr = RecordingASR()
        let vad = VADGateControl(flag: AtomicFlag()); vad.setEnabled(true)
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
        for _ in 0..<20 { cont.yield(buffer(level: 0.001)) }      // 80 ms chunks of noise
        for _ in 0..<5 { cont.yield(buffer(level: 0.05)) }        // speech
        cont.finish()
        await ASRLoop.run(stream: stream, asr: asr, control: ASRResetControl(), vad: vad)
        XCTAssertEqual(asr.resets, 1)
        XCTAssertGreaterThanOrEqual(asr.processed, 5 + 3); XCTAssertLessThanOrEqual(asr.processed, 5 + 4 + 1)
        XCTAssertEqual(vad.stats.opens, 1)
    }

    /// Barge-in: while the assistant plays the gate is held open, so quiet audio before and at the start of the
    /// interrupting words reaches the ASR in order, with one reset when playback began and none at the barge.
    func testGateHeldOpenByPlaybackFeedsEveryChunkWithoutResetAtTheBarge() async {
        let asr = RecordingASR()
        let vad = VADGateControl(flag: AtomicFlag()); vad.setEnabled(true)
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
        for _ in 0..<10 { cont.yield(buffer(level: 0.001)) }      // idle: gated
        for _ in 0..<60 { cont.yield(buffer(level: 0.001)) }      // playback: quiet post-AEC mic, 4.8 s (past the 2.5 s hangover)
        for _ in 0..<5 { cont.yield(buffer(level: 0.05)) }        // the interrupting voice
        cont.finish()
        let seen = OSAllocatedUnfairLock(initialState: 0)
        // The hold applies from the 11th chunk on; the closure is read once per chunk.
        await ASRLoop.run(stream: stream, asr: asr, control: ASRResetControl(), vad: vad,
                          holdOpen: { seen.withLock { $0 += 1; return $0 > 10 } })
        XCTAssertEqual(asr.resets, 1, "one reset when playback opened the gate, none when the voice arrived")
        XCTAssertGreaterThanOrEqual(asr.processed, 65, "all playback and voice chunks reach the ASR (plus the replayed pre-roll)")
        XCTAssertEqual(vad.stats.opens, 1)
    }

    func testPlaybackHoldsGateOnlyWhileSpeakingAndInTheTail() {
        XCTAssertTrue(SilenceArming.holdsGate(playbackActive: true, msSincePlaybackEnd: nil))
        XCTAssertTrue(SilenceArming.holdsGate(playbackActive: false, msSincePlaybackEnd: 300))
        XCTAssertFalse(SilenceArming.holdsGate(playbackActive: false, msSincePlaybackEnd: 900))
        XCTAssertFalse(SilenceArming.holdsGate(playbackActive: false, msSincePlaybackEnd: nil))
    }

    func testHoldKeepsTheGateOpenPastTheHangoverAndReplaysPreRollOnce() {
        var gate = Gate()
        for i in 0..<10 { _ = gate.feed(i, rms: 0.001, durationSec: 0.08) }
        let first = gate.hold(100)
        XCTAssertTrue(first.reset); XCTAssertEqual(first.forward.last, 100); XCTAssertGreaterThan(first.forward.count, 1)
        for i in 101..<200 {   // 7.9 s held: never closes
            let o = gate.hold(i); XCTAssertFalse(o.reset); XCTAssertEqual(o.forward, [i])
        }
        XCTAssertTrue(gate.isOpen)
        for i in 200..<240 { _ = gate.feed(i, rms: 0.001, durationSec: 0.08) }   // hold released: the normal hangover closes it
        XCTAssertFalse(gate.isOpen)
    }

    /// A barge the level gate confirmed whose first partial lands inside the post-playback tail: the silence EOU ends it
    /// once the tail is over; an unconfirmed tail utterance (the assistant's echo) never is silence-ended.
    func testSilenceEndsAConfirmedBargeUtteranceStartedInTheTail() {
        let during = SilenceArmingRule.startedDuringSpeech(true, bargeConfirmed: true)
        XCTAssertFalse(during)
        func armed(_ d: Bool, _ ms: Double) -> Bool {
            SilenceArmingRule.armed(listening: true, playbackActive: false, msSincePlaybackEnd: ms, utteranceStartedDuringSpeech: d)
        }
        XCTAssertFalse(armed(during, 431), "still inside the 600 ms tail")
        XCTAssertTrue(armed(during, 700), "past the tail: silence may end the utterance")
        let echo = SilenceArmingRule.startedDuringSpeech(true, bargeConfirmed: false)
        XCTAssertTrue(echo)
        XCTAssertFalse(armed(echo, 5000), "an unconfirmed utterance that began in the tail ends only on the model's EOU")
    }

    func testASRLoopWithoutGateControlBehavesAsBefore() async {
        let asr = RecordingASR()
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .unbounded)
        for _ in 0..<8 { cont.yield(buffer(level: 0.001)) }
        cont.finish()
        await ASRLoop.run(stream: stream, asr: asr, control: ASRResetControl())
        XCTAssertEqual(asr.processed, 8); XCTAssertEqual(asr.resets, 0)
    }

    /// The real renderer consumes the policy glow: more glow layers brighten the halo around the eyes (full > simplified > off).
    func testRealFaceRendererFollowsTheGlowPolicy() throws {
        let size = CGSize(width: 428, height: 926)
        func lum(_ q: GlowQuality) throws -> Double {
            let scratch = FaceScratch()
            let view = Canvas(opaque: true, rendersAsynchronously: false) { ctx, sz in
                FaceShapes.draw(&ctx, size: sz, p: .neutral, accent: FaceController.parse("#4FC3F7"), now: 1.0, scratch: scratch, glow: q)
            }.frame(width: size.width, height: size.height)
            let r = ImageRenderer(content: view); r.scale = 1
            return HarnessCommandsFace.Pixels(try XCTUnwrap(r.cgImage)).meanLuminance(FaceShapes.eyeRegion(in: size))
        }
        let (f, s, o) = (try lum(.full), try lum(.simplified), try lum(.off))
        XCTAssertGreaterThan(f, s); XCTAssertGreaterThan(s, o); XCTAssertGreaterThan(o, 0.01)   // off still draws the eyes
    }

    func testSleepyAndIdleFaceIntervalsFollowTheThermalCap() {
        let g = governor()
        XCTAssertEqual(g.faceInterval(.idle), 1.0 / 24, accuracy: 1e-9)
        XCTAssertEqual(g.faceInterval(.sleepy), 1.0 / 15, accuracy: 1e-9)
        g.force(.serious)
        XCTAssertEqual(g.faceInterval(.active), 1.0 / 20, accuracy: 1e-9)
        XCTAssertEqual(g.faceInterval(.idle), 1.0 / 20, accuracy: 1e-9)
        g.force(.critical)
        XCTAssertEqual(g.faceInterval(.idle), 1.0 / 15, accuracy: 1e-9)
    }
}
