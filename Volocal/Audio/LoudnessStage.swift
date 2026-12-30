import AVFoundation
import AudioToolbox
import Atomics
import Foundation

// The loudness stage of the companion graph (docs/ai/companion-voice-plan.md 2.5): every synthesized voice, plain or
// effected, is brought to one speech level and kept under full scale. Four steps per sample:
//   1. gain: a measured speech level (power average over the 10 ms blocks that are speech) drives the gain that puts the
//      speech at `Loudness.targetDb` before the soft clip, and a trim, steered by the measured level after the soft clip
//      (`outputTargetDb`), moves it until the speech that leaves the stage is at that level, so a quiet voice and a loud one,
//      the plain voice and the effect, end at the same level whatever their crest factor;
//   2. soft clip: below `kneeStart` the signal is untouched; above it a tanh curve bends it toward `clipCeiling`, which
//      is what lets the average speech level rise by 12 dB or more when the voice's own peaks are 13 dB above its average;
//   3. band limit: a 2nd-order low-pass at `bandLimitHz` (what the iOS mixer's 24 to 48 kHz conversion passes anyway). The clipped
//      peaks carry energy up to Nyquist, which the conversion turns into peaks up to 1.4 times the sample peaks (measured 1.07 to
//      1.18 at the mixer's output with a sample peak of 0.83); without that energy the sample peaks are the output's peaks;
//   4. look-ahead peak limiter: holds the final peak under `limiterCeiling` whatever the first three steps do (a jump of the
//      level estimate, a click in the source), 2 ms ahead, released over 30 ms.

enum Loudness {
    /// Speech level the gain aims at, dBFS RMS, measured before the soft clip.
    static let targetDb: Float = 1.0
    /// Speech level that leaves the soft clip, dBFS RMS: what the trim steers to.
    static let outputTargetDb: Float = -5.0
    /// The trim moves by this fraction of the level error (dB) at every speech block, within +-`trimLimitDb`.
    static let trimRate: Float = 0.03
    static let trimLimitDb: Float = 8
    /// The output level is averaged over 30 speech blocks (the loop must be slower than its own measurement).
    static let outputAveragingBlocks: Float = 30
    /// A 10 ms block whose RMS is at or above this counts as speech (the same rule the validation's analysis uses).
    static let speechGate: Float = 0.02
    static let blockSamples = 240
    /// The level estimate averages the speech blocks over 1 s (100 blocks); the first blocks after a start weigh more.
    static let averagingBlocks: Float = 100
    /// Level assumed until real speech has been heard (the plain voice's measured speech RMS), worth `priorBlocks` blocks.
    static let priorRMS: Float = 0.12
    static let priorBlocks: Float = 4
    static let minGainDb: Float = -12, maxGainDb: Float = 30
    static let kneeStart: Float = 0.4, clipCeiling: Float = 0.83
    /// Under full scale after the mixer's 24 to 48 kHz conversion, which overshoots the band-limited samples by a few percent.
    static let limiterCeiling: Float = 0.9
    static let bandLimitHz = 9_000.0
    static let lookahead = 48            // 2 ms at 24 kHz
    static let limiterReleaseSeconds = 0.030
    /// Gain reduction above this counts a sample as limited (the stats).
    static let limitedThreshold: Float = 0.98

    static let subType = "ldnl"
}

/// What the stage reports to the harness. Written once per render, relaxed.
struct LoudnessStats {
    var speechBlocks = 0
    var limitedSamples = 0
    var clippedSamples = 0
    var totalSamples = 0
    var maxReductionDb: Float = 0
    var minGainDb: Float = 0, maxGainDb: Float = 0
    var levelDb: Float = 0
    var peak: Float = 0
}

/// The stage's DSP on plain buffers (the audio unit and the tests both drive it). Allocates once in `init`.
struct LoudnessDSP {
    private let delayLine: UnsafeMutablePointer<Float>
    private let ratios: UnsafeMutablePointer<Float>
    private let holds: UnsafeMutablePointer<Float>
    private var bandLimit = CompanionBiquad.lowPass(Loudness.bandLimitHz, q: 0.7071067811865476, sr: CompanionVoice.sampleRate)
    private var cursor = 0
    private var smoothed: Float = 1
    private let release: Float
    private let targetRMS: Float

    private var blockSum: Float = 0, clipSum: Float = 0
    private var blockFill = 0
    private var outMeanSquare: Float = 0, outWeight: Float = 0
    private var trimDb: Float = 0
    private var meanSquare: Float
    private var weight: Float
    private var gain: Float, gainStep: Float = 0, rampLeft = 0, gainTarget: Float

    private(set) var stats = LoudnessStats()

    init() {
        let l = Loudness.lookahead
        delayLine = .allocate(capacity: l); delayLine.initialize(repeating: 0, count: l)
        ratios = .allocate(capacity: l); ratios.initialize(repeating: 1, count: l)
        holds = .allocate(capacity: l); holds.initialize(repeating: 1, count: l)
        release = Float(exp(-1 / (Loudness.limiterReleaseSeconds * CompanionVoice.sampleRate)))
        targetRMS = powf(10, Loudness.targetDb / 20)
        meanSquare = Loudness.priorRMS * Loudness.priorRMS
        weight = Loudness.priorBlocks
        gain = LoudnessDSP.gain(for: meanSquare, target: targetRMS)
        gainTarget = gain
        stats.minGainDb = 20 * log10f(gain); stats.maxGainDb = stats.minGainDb
    }

    func deallocate() { delayLine.deallocate(); ratios.deallocate(); holds.deallocate() }

    private static func gain(for meanSquare: Float, target: Float) -> Float {
        let g = target / max(meanSquare.squareRoot(), 1e-5)
        return min(max(g, powf(10, Loudness.minGainDb / 20)), powf(10, Loudness.maxGainDb / 20))
    }

    /// Clears the delay line and the limiter's release (a stopped reply must not ring on). The level estimate stays: it is
    /// a property of the voice, not of the reply.
    mutating func flush() {
        for i in 0..<Loudness.lookahead { delayLine[i] = 0; ratios[i] = 1; holds[i] = 1 }
        cursor = 0; smoothed = 1
        bandLimit.clearState()
        blockSum = 0; clipSum = 0; blockFill = 0
    }

    mutating func resetStats() {
        stats = LoudnessStats()
        let db = 20 * log10f(gain)
        stats.minGainDb = db; stats.maxGainDb = db
    }

    /// Soft clip: untouched up to the knee, then bent toward the ceiling.
    @inline(__always)
    private static func softClip(_ v: Float) -> Float {
        let a = abs(v)
        guard a > Loudness.kneeStart else { return v }
        let room = Loudness.clipCeiling - Loudness.kneeStart
        let y = Loudness.kneeStart + room * tanhf((a - Loudness.kneeStart) / room)
        return v < 0 ? -y : y
    }

    @_optimize(speed)
    mutating func process(_ buf: UnsafeMutablePointer<Float>, frames: Int) {
        let l = Loudness.lookahead
        for i in 0..<frames {
            let x = buf[i]
            // Level: power of each 10 ms block; speech blocks update the estimate and set the next block's gain.
            blockSum += x * x; blockFill += 1
            if blockFill == Loudness.blockSamples {
                let ms = blockSum / Float(Loudness.blockSamples)
                if ms >= Loudness.speechGate * Loudness.speechGate {
                    weight = min(weight + 1, Loudness.averagingBlocks)
                    meanSquare += (ms - meanSquare) / weight
                    stats.speechBlocks += 1
                    outWeight = min(outWeight + 1, Loudness.outputAveragingBlocks)
                    outMeanSquare += (clipSum / Float(Loudness.blockSamples) - outMeanSquare) / outWeight
                    let error = Loudness.outputTargetDb - 10 * log10f(max(outMeanSquare, 1e-12))
                    trimDb = min(max(trimDb + Loudness.trimRate * error, -Loudness.trimLimitDb), Loudness.trimLimitDb)
                    gainTarget = LoudnessDSP.gain(for: meanSquare, target: targetRMS) * powf(10, trimDb / 20)
                    gainStep = (gainTarget - gain) / Float(Loudness.blockSamples); rampLeft = Loudness.blockSamples
                }
                blockSum = 0; clipSum = 0; blockFill = 0
            }
            if rampLeft > 0 { gain += gainStep; rampLeft -= 1; if rampLeft == 0 { gain = gainTarget } }

            let boosted = x * gain
            let v = LoudnessDSP.softClip(boosted)
            clipSum += v * v
            if abs(boosted) > Loudness.kneeStart { stats.clippedSamples += 1 }

            // Limiter: the ratio that would bring this sample to the ceiling, the minimum over the last `l` samples, then the
            // average of those minima over `l`: the gain at the delayed sample is at most the ratio that sample needs.
            let w = bandLimit.run(v)
            let r = min(1, Loudness.limiterCeiling / max(abs(w), 1e-9))
            ratios[cursor] = r
            var m: Float = 1
            for k in 0..<l { m = min(m, ratios[k]) }
            holds[cursor] = m
            var sum: Float = 0
            for k in 0..<l { sum += holds[k] }
            let g = sum / Float(l)
            smoothed = g < smoothed ? g : smoothed + (1 - release) * (g - smoothed)
            // The sample written `l - 1` calls ago (the slot after `cursor`): the one the averaged ratios above belong to.
            let delayed = delayLine[cursor + 1 == l ? 0 : cursor + 1]
            delayLine[cursor] = w
            cursor += 1; if cursor == l { cursor = 0 }
            var out = delayed * smoothed
            out = min(max(out, -Loudness.limiterCeiling), Loudness.limiterCeiling)
            buf[i] = out

            if smoothed < Loudness.limitedThreshold { stats.limitedSamples += 1 }
            let reduction = -20 * log10f(max(smoothed, 1e-6))
            if reduction > stats.maxReductionDb { stats.maxReductionDb = reduction }
            let a = abs(out); if a > stats.peak { stats.peak = a }
        }
        stats.totalSamples += frames
        stats.levelDb = 10 * log10f(max(meanSquare, 1e-12))
        let db = 20 * log10f(gain)
        stats.minGainDb = min(stats.minGainDb, db); stats.maxGainDb = max(stats.maxGainDb, db)
    }
}

/// The unit's state and per-render routine: reads the shared flags, drives `LoudnessDSP`, publishes the stats.
final class LoudnessState {
    let control: CompanionControl
    private var dsp = LoudnessDSP()
    private var seenGeneration: UInt8
    private var seenStatsReset: UInt8

    init(control: CompanionControl) {
        self.control = control
        seenGeneration = control.resetGeneration.load(ordering: .relaxed)
        seenStatsReset = control.loudnessStatsReset.load(ordering: .relaxed)
    }
    deinit { dsp.deallocate() }

    @_optimize(speed)
    func process(_ buf: UnsafeMutablePointer<Float>, frames: Int) {
        let generation = control.resetGeneration.load(ordering: .acquiring)
        if generation != seenGeneration { dsp.flush(); seenGeneration = generation }
        let statsReset = control.loudnessStatsReset.load(ordering: .acquiring)
        if statsReset != seenStatsReset { dsp.resetStats(); seenStatsReset = statsReset }
        #if DEBUG
        control.chainCapture.append(UnsafePointer(buf), frames: frames, sampleRate: CompanionVoice.sampleRate)
        #endif
        dsp.process(buf, frames: frames)
        let s = dsp.stats
        control.publishLoudness(s)
    }
}

final class LoudnessUnit: CompanionUnitBase {
    static let registered: Bool = {
        AUAudioUnit.registerSubclass(LoudnessUnit.self, as: CompanionVoice.description(subType: Loudness.subType), name: "Volocal: Loudness", version: 1)
        return true
    }()
}
