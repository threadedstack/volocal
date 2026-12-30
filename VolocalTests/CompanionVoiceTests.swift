import XCTest
@testable import Volocal

// target: sim
/// The companion voice DSP (docs/ai/companion-voice-plan.md section 3, step 1), on buffers.
final class CompanionVoiceTests: XCTestCase {
    private let sr = 24_000

    private func rms(_ x: ArraySlice<Float>) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(x.count, 1)))
    }

    private func runDSP(_ input: [Float], aComb: Float, aVoc: Float, aPass: Float) -> [Float] {
        var dsp = CompanionDSP(); defer { dsp.deallocate() }
        return input.map { dsp.process($0, aComb: aComb, aVoc: aVoc, aPass: aPass) }
    }

    private func tone(_ hz: Double, seconds: Double, amp: Float = 0.3) -> [Float] {
        (0..<Int(seconds * Double(sr))).map { amp * Float(sin(2 * Double.pi * hz * Double($0) / Double(sr))) }
    }

    /// A voiced-like signal: a 130 Hz pulse train with gaps, so speech time advances and stops.
    private func speechLike(seconds: Double) -> [Float] {
        let n = Int(seconds * Double(sr))
        return (0..<n).map { i in
            let t = Double(i) / Double(sr)
            let gate = (Int(t * 2) % 2 == 0) ? 1.0 : 0.0
            return Float(gate * 0.3 * (sin(2 * Double.pi * 180 * t) + 0.5 * sin(2 * Double.pi * 1400 * t + 1)))
        }
    }

    func testCombImpulseHasA5msEchoOfPointOneFive() {
        var impulse = [Float](repeating: 0, count: 600); impulse[0] = 1
        let y = runDSP(impulse, aComb: 0.15, aVoc: 0, aPass: 0)
        XCTAssertEqual(y[0], 0.85, accuracy: 1e-6)   // dry share 1 - a_comb
        XCTAssertEqual(y[120], 0.15, accuracy: 1e-6)  // the 5 ms echo
        XCTAssertEqual(y[240], 0.15 * 0.15, accuracy: 1e-6)   // fed back at 0.15
        XCTAssertEqual(y[60], 0, accuracy: 1e-7)
    }

    func testVocoderOfSilenceIsSilence() {
        let y = runDSP([Float](repeating: 0, count: 24_000), aComb: 0, aVoc: 1, aPass: 0)
        XCTAssertEqual(y.max() ?? 1, 0)
        XCTAssertEqual(y.min() ?? 1, 0)
    }

    func testVocoderOfA220HzToneIsWithin1dBOfTheInputAfter2s() {
        let x = tone(220, seconds: 3)
        let y = runDSP(x, aComb: 0, aVoc: 1, aPass: 0)
        let last = (2 * sr)..<(3 * sr)
        let db = 20 * log10(rms(y[last]) / rms(x[last]))
        XCTAssertEqual(db, 0, accuracy: 1.0, "vocoder level vs input \(db) dB")
    }

    func testBreathingAmountsStayInRangeAndThePhasesDiffer() {
        var comb = PhaseIntegrator(axis: 0), voc = PhaseIntegrator(axis: 1), dual = PhaseIntegrator(axis: 2)
        var seen = Set<Int>()
        for i in 0..<(sr * 30) {
            comb.step(); voc.step(); dual.step()
            if i % 2_400 == 0 {
                let a = comb.amount(peak: 0.30), b = voc.amount(peak: 0.30), c = dual.amount(peak: 0.18)
                XCTAssertTrue((0...0.30).contains(a) && (0...0.30).contains(b) && (0...0.18).contains(c))
                seen.insert(Int(a / 0.30 * 100) * 10_000 + Int(b / 0.30 * 100) * 100 + Int(c / 0.18 * 100))
            }
        }
        XCTAssertGreaterThan(seen.count, 100)   // the three axes do not move together
        let start = (PhaseIntegrator(axis: 0).phi, PhaseIntegrator(axis: 1).phi, PhaseIntegrator(axis: 2).phi)
        XCTAssertNotEqual(start.0, start.1); XCTAssertNotEqual(start.1, start.2); XCTAssertNotEqual(start.0, start.2)
    }

    func testSpeechTimeStandsStillThroughSilenceAfterTheHangover() {
        var timer = SpeechTimer()
        XCTAssertTrue(timer.counts(0.5))
        var counted = 0
        for _ in 0..<sr { if timer.counts(0) { counted += 1 } }
        XCTAssertEqual(counted, CompanionVoice.hangoverSamples)   // exactly the 100 ms after the sample, then nothing
        for _ in 0..<sr { XCTAssertFalse(timer.counts(0)) }
        XCTAssertTrue(timer.counts(2e-4))
    }

    func testAGenerationBumpMakesASecondRunEqualTheFirst() {
        let control = CompanionControl()
        let stage = CompanionStageState(control: control)
        let input = speechLike(seconds: 2)
        var first = input
        first.withUnsafeMutableBufferPointer { stage.process($0.baseAddress!, frames: $0.count) }
        control.requestReset()
        var second = input
        second.withUnsafeMutableBufferPointer { stage.process($0.baseAddress!, frames: $0.count) }
        XCTAssertEqual(first, second)
        XCTAssertEqual(CompanionClock.generation(control.clock.load(ordering: .acquiring)), 1)
    }

    func testStageOutputIsBitExactAtBufferSizes64_256_512() {
        let input = speechLike(seconds: 3)
        var outputs: [[Float]] = []
        for size in [64, 256, 512] {
            let stage = CompanionStageState(control: CompanionControl())
            var y = input
            y.withUnsafeMutableBufferPointer { p in
                var at = 0
                while at < p.count { let n = min(size, p.count - at); stage.process(p.baseAddress! + at, frames: n); at += n }
            }
            outputs.append(y)
        }
        XCTAssertEqual(outputs[0], outputs[1])
        XCTAssertEqual(outputs[1], outputs[2])
        XCTAssertNotEqual(outputs[0], input)
    }

    func testDualGainFollowingTheClockWordMatchesTheFormula() {
        let control = CompanionControl()
        let stage = CompanionStageState(control: control)
        let dual = DualGainState(control: control)
        let input = speechLike(seconds: 4)
        var reference = PhaseIntegrator(axis: 2)
        var ones = [Float](repeating: 1, count: 480)
        var at = 0
        while at + 480 <= input.count {
            var chunk = Array(input[at..<(at + 480)])
            chunk.withUnsafeMutableBufferPointer { stage.process($0.baseAddress!, frames: $0.count) }
            ones = [Float](repeating: 1, count: 480)
            dual.process(&ones, frames: 480)
            at += 480
            // The dual unit has just consumed every count the stage published; the formula at that count must agree.
            while reference.count < stage.speechFrames { reference.step() }
            XCTAssertEqual(ones[479], reference.amount(peak: CompanionVoice.dualPeak) * CompanionVoice.makeupGain, accuracy: 1e-6)
        }
        XCTAssertGreaterThan(stage.speechFrames, 0)
    }

    func testDualGainHoldsTheAmountThroughASpanShorterThanTheBuffer() {
        let control = CompanionControl()
        control.clock.store(CompanionClock.pack(generation: 0, count: 100), ordering: .releasing)
        let dual = DualGainState(control: control)
        var ones = [Float](repeating: 1, count: 480)
        dual.process(&ones, frames: 480)
        var reference = PhaseIntegrator(axis: 2)
        for _ in 0..<100 { reference.step() }
        XCTAssertEqual(ones[479], reference.amount(peak: CompanionVoice.dualPeak) * CompanionVoice.makeupGain, accuracy: 1e-6)
        XCTAssertEqual(ones[200], ones[479], accuracy: 1e-7)   // held after the 100th count
    }

    func testMakeupGainIsPlusSixDbOnBothBranches() {
        // Plan 2.6: the effect plays as loud as the plain voice. The EQ carries -2.5 dB plus the make-up on branch A; the dual
        // unit's fixed amount carries the same make-up on branch B, so the harmony keeps its approved share of the dry voice.
        XCTAssertEqual(CompanionVoice.makeupGain, 2.0, accuracy: 1e-6)
        XCTAssertEqual(CompanionVoice.eqGlobalGainDb, -2.5 + 6.02, accuracy: 0.01)
        let control = CompanionControl()
        control.breathing.store(0, ordering: .relaxed)
        let dual = DualGainState(control: control)
        var ones = [Float](repeating: 1, count: 480)
        dual.process(&ones, frames: 480)   // no ramp is active: the first call primes the state and applies the fixed amount
        XCTAssertEqual(ones[479], CompanionVoice.dualFixed * CompanionVoice.makeupGain, accuracy: 1e-6)
    }

    func testToggleRampMovesLinearlyOver20ms() {
        var ramp = AmountRamp()
        _ = ramp.next(0.3)
        ramp.retarget()
        var values: [Float] = []
        for _ in 0..<(CompanionVoice.rampSamples + 5) { values.append(ramp.next(0)) }
        XCTAssertEqual(values[0], 0.3, accuracy: 1e-6)
        XCTAssertEqual(values[CompanionVoice.rampSamples / 2], 0.15, accuracy: 0.002)
        XCTAssertEqual(values.last!, 0)
    }

    func testEffectOffCopiesInputToOutput() {
        let control = CompanionControl()
        control.effectOn.store(0, ordering: .relaxed)
        let stage = CompanionStageState(control: control)
        var y = speechLike(seconds: 1)
        let x = y
        y.withUnsafeMutableBufferPointer { stage.process($0.baseAddress!, frames: $0.count) }
        XCTAssertEqual(x, y)
    }

    func testVoiceSettingsDefaultToBothSwitchesOnAndDecodeLeniently() throws {
        XCTAssertTrue(VoiceSettings().companionEffect)
        XCTAssertTrue(VoiceSettings().breathing)
        let old = try JSONDecoder().decode(VoiceSettings.self, from: Data(#"{"voiceName":"alba","speed":1.2}"#.utf8))
        XCTAssertTrue(old.companionEffect); XCTAssertTrue(old.breathing)
        let off = try JSONDecoder().decode(VoiceSettings.self, from: Data(#"{"companionEffect":false,"breathing":"x"}"#.utf8))
        XCTAssertFalse(off.companionEffect); XCTAssertTrue(off.breathing)
    }
}
