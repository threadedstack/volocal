import XCTest
@testable import Volocal

// target: sim
/// The loudness stage's DSP (docs/ai/companion-voice-plan.md 2.5), on buffers.
final class LoudnessStageTests: XCTestCase {
    private let sr = 24_000

    /// A voiced-like signal with speech's crest factor: a harmonic series under a syllable-rate envelope, level `rms` over its active parts.
    private func speechLike(seconds: Double, rms: Float) -> [Float] {
        let n = Int(seconds * Double(sr))
        var x = (0..<n).map { i -> Float in
            let t = Double(i) / Double(sr)
            let env = max(0, sin(2 * Double.pi * 3.5 * t))   // syllables, with gaps
            var v = 0.0
            for h in 1...8 { v += sin(2 * Double.pi * 140 * Double(h) * t + Double(h)) / Double(h) }
            return Float(env * v)
        }
        let active = x.filter { abs($0) > 1e-4 }
        let level = sqrt(active.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(active.count))
        x = x.map { $0 * rms / Float(level) }
        return x
    }

    private func run(_ input: [Float], block: Int = 480) -> (out: [Float], stats: LoudnessStats) {
        var dsp = LoudnessDSP(); defer { dsp.deallocate() }
        var out = input
        var at = 0
        while at < out.count {
            let n = min(block, out.count - at)
            out.withUnsafeMutableBufferPointer { dsp.process($0.baseAddress! + at, frames: n) }
            at += n
        }
        return (out, dsp.stats)
    }

    /// Speech RMS in dBFS over the 10 ms blocks at or above the gate (the validation's speech-frame rule).
    private func speechDb(_ x: ArraySlice<Float>) -> Double {
        var sum = 0.0, n = 0
        var i = x.startIndex
        while i + 240 <= x.endIndex {
            let ms = x[i..<(i + 240)].reduce(0.0) { $0 + Double($1) * Double($1) } / 240
            if ms.squareRoot() >= 0.02 { sum += ms * 240; n += 240 }
            i += 240
        }
        return 10 * log10(sum / Double(max(n, 1)))
    }

    func testSpeechRisesByAtLeast12dBAndStaysUnderFullScale() {
        let x = speechLike(seconds: 8, rms: 0.123)   // -18.2 dBFS, the plain voice's measured level
        let (y, _) = run(x)
        let tail = (3 * sr)..<x.count
        XCTAssertGreaterThanOrEqual(speechDb(y[tail]) - speechDb(x[tail]), 12.0)
        XCTAssertLessThanOrEqual(y.map { abs($0) }.max() ?? 1, Loudness.limiterCeiling + 1e-6)
    }

    func testQuietAndLoudVoicesEndAtTheSameLevel() {
        let tail = (4 * sr)..<(8 * sr)
        let a = speechDb(run(speechLike(seconds: 8, rms: 0.05)).out[tail])
        let b = speechDb(run(speechLike(seconds: 8, rms: 0.2)).out[tail])
        XCTAssertEqual(a, b, accuracy: 1.0, "levels \(a) and \(b) dBFS")
    }

    func testSilenceStaysSilent() {
        let (y, stats) = run([Float](repeating: 0, count: 24_000))
        XCTAssertEqual(y.map { abs($0) }.max() ?? 1, 0)
        XCTAssertEqual(stats.speechBlocks, 0)
    }

    func testFullScaleBurstNeverExceedsTheCeiling() {
        // Square bursts at full scale after silence: the soft clip and the limiter bring them under the ceiling, whatever the gain.
        var x = [Float](repeating: 0, count: 6_000)
        x += (0..<2_400).map { ($0 / 60) % 2 == 0 ? Float(1) : Float(-1) }
        x += [Float](repeating: 0, count: 6_000)
        let (y, _) = run(x)
        XCTAssertLessThanOrEqual(y.map { abs($0) }.max() ?? 1, Loudness.limiterCeiling + 1e-6)
    }

    func testOutputDoesNotDependOnTheBufferSize() {
        let x = speechLike(seconds: 3, rms: 0.1)
        let a = run(x, block: 64).out, b = run(x, block: 256).out, c = run(x, block: 512).out
        XCTAssertEqual(a, b); XCTAssertEqual(b, c)
    }

    func testLevelEstimateIgnoresGapsBetweenChunks() {
        // The same speech, once whole and once cut into pieces with silent gaps of odd lengths between them (a synthesizer that
        // runs slower than real time): blocks that are partly gap hold only part of the energy and must not enter the estimate.
        let x = speechLike(seconds: 8, rms: 0.123)
        var y: [Float] = []
        var at = 0, k = 0
        while at < x.count {
            let n = min(1_200 + 37 * (k % 5), x.count - at)
            y += x[at..<(at + n)]; y += [Float](repeating: 0, count: 101 + 53 * (k % 7)); at += n; k += 1
        }
        let whole = run(x).stats, gapped = run(y).stats
        XCTAssertEqual(gapped.levelDb, whole.levelDb, accuracy: 0.3, "estimates \(gapped.levelDb) and \(whole.levelDb) dB")
        XCTAssertEqual(gapped.maxGainDb, whole.maxGainDb, accuracy: 1.0)
    }

    func testPeaksBelowTheKneeAreUntouchedExceptForTheGain() {
        // A quiet tone below the gate: the gain is the prior's and nothing is clipped.
        let x = (0..<12_000).map { 0.004 * Float(sin(2 * Double.pi * 300 * Double($0) / 24_000)) }
        let (y, stats) = run(x)
        XCTAssertEqual(stats.clippedSamples, 0)
        XCTAssertEqual(stats.limitedSamples, 0)
        XCTAssertGreaterThan(y.map { abs($0) }.max() ?? 0, 0.004)
    }
}
