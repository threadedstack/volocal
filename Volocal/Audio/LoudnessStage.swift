import AVFoundation
import AudioToolbox
import Atomics
import Foundation

// The loudness stage of the companion graph (docs/ai/companion-voice-plan.md 2.5): every synthesized voice, plain or
// effected, is brought to one speech level and kept under full scale. Four steps per sample:
//   1. gain: a measured speech level (power average over the 10 ms blocks that are speech throughout: block RMS at the gate and every 2.5 ms quarter at a quarter of it) drives the gain that puts the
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
    /// A speech block must also be speech throughout: each of its four 2.5 ms quarters has an RMS of at least `speechGate / 4`.
    /// A block that is partly a gap between synthesized chunks (or a pause inside the stream) holds only part of the speech's
    /// energy and would pull the level estimate, and the trim that follows it, down by however many gaps fall inside blocks.
    static let quarterSamples = 60
    static let quarterGate: Float = speechGate / 4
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

/// The stage's DSP on plain buffers (the audio unit and the tests both drive it). Allocates once in `init`. The render path
/// is O(1) per sample: the limiter's windowed minimum is a monotonic queue and its average a running sum, and nothing in the loop calls a generic or logarithmic function (the stats take their logarithms
/// once per call), so the stage costs the same in a Debug build as in a release one.
struct LoudnessDSP {
    private let delayLine: UnsafeMutablePointer<Float>
    private let holds: UnsafeMutablePointer<Float>
    private let queueValue: UnsafeMutablePointer<Float>
    private let queueIndex: UnsafeMutablePointer<Int>
    private static let queueCapacity = Loudness.lookahead + 1
    private var bandLimit = CompanionBiquad.lowPass(Loudness.bandLimitHz, q: 0.7071067811865476, sr: CompanionVoice.sampleRate)
    private var cursor = 0
    private var smoothed: Float = 1
    private var holdSum = Double(Loudness.lookahead)
    private var queueHead = 0, queueTail = 0, queueCount = 0, sampleCounter = 0
    private let release: Float
    private let targetRMS: Float

    private var blockSum: Float = 0, clipSum: Float = 0, quarterSum: Float = 0
    private var quietestQuarter = Float.greatestFiniteMagnitude   // lowest quarter mean square in the block so far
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
        holds = .allocate(capacity: l); holds.initialize(repeating: 1, count: l)
        queueValue = .allocate(capacity: LoudnessDSP.queueCapacity); queueValue.initialize(repeating: 1, count: LoudnessDSP.queueCapacity)
        queueIndex = .allocate(capacity: LoudnessDSP.queueCapacity); queueIndex.initialize(repeating: 0, count: LoudnessDSP.queueCapacity)
        release = Float(exp(-1 / (Loudness.limiterReleaseSeconds * CompanionVoice.sampleRate)))
        targetRMS = powf(10, Loudness.targetDb / 20)
        meanSquare = Loudness.priorRMS * Loudness.priorRMS
        weight = Loudness.priorBlocks
        gain = LoudnessDSP.gain(for: meanSquare, target: targetRMS)
        gainTarget = gain
        stats.minGainDb = 20 * log10f(gain); stats.maxGainDb = stats.minGainDb
    }

    func deallocate() { delayLine.deallocate(); holds.deallocate(); queueValue.deallocate(); queueIndex.deallocate() }

    private static func gain(for meanSquare: Float, target: Float) -> Float {
        let g = target / max(meanSquare.squareRoot(), 1e-5)
        return min(max(g, powf(10, Loudness.minGainDb / 20)), powf(10, Loudness.maxGainDb / 20))
    }

    /// Clears the delay line and the limiter's release (a stopped reply must not ring on). The level estimate stays: it is
    /// a property of the voice, not of the reply.
    mutating func flush() {
        for i in 0..<Loudness.lookahead { delayLine[i] = 0; holds[i] = 1 }
        holdSum = Double(Loudness.lookahead)
        queueHead = 0; queueTail = 0; queueCount = 0
        cursor = 0; smoothed = 1
        bandLimit.clearState()
        blockSum = 0; clipSum = 0; quarterSum = 0; quietestQuarter = .greatestFiniteMagnitude; blockFill = 0
    }

    mutating func resetStats() {
        stats = LoudnessStats()
        let db = 20 * log10f(gain)
        stats.minGainDb = db; stats.maxGainDb = db
    }

    /// One 10 ms block of speech has ended: the estimates, the trim and the next gain ramp.
    @inline(__always)
    private mutating func endBlock() {
        let n = Float(Loudness.blockSamples)
        let ms = blockSum / n
        if ms >= Loudness.speechGate * Loudness.speechGate && quietestQuarter >= Loudness.quarterGate * Loudness.quarterGate {
            weight = min(weight + 1, Loudness.averagingBlocks)
            meanSquare += (ms - meanSquare) / weight
            stats.speechBlocks += 1
            outWeight = min(outWeight + 1, Loudness.outputAveragingBlocks)
            outMeanSquare += (clipSum / n - outMeanSquare) / outWeight
            let error = Loudness.outputTargetDb - 10 * log10f(max(outMeanSquare, 1e-12))
            trimDb = min(max(trimDb + Loudness.trimRate * error, -Loudness.trimLimitDb), Loudness.trimLimitDb)
            gainTarget = LoudnessDSP.gain(for: meanSquare, target: targetRMS) * powf(10, trimDb / 20)
            gainStep = (gainTarget - gain) / n; rampLeft = Loudness.blockSamples
        }
        blockSum = 0; clipSum = 0; quietestQuarter = .greatestFiniteMagnitude; blockFill = 0
    }

    @_optimize(speed)
    mutating func process(_ buf: UnsafeMutablePointer<Float>, frames: Int) {
        let l = Loudness.lookahead, cap = LoudnessDSP.queueCapacity
        let knee = Loudness.kneeStart, room = Loudness.clipCeiling - Loudness.kneeStart, invRoom = 1 / room
        let ceiling = Loudness.limiterCeiling, ceilingNeg = -Loudness.limiterCeiling
        let decay = 1 - release, limitedBelow = Loudness.limitedThreshold
        var cur = cursor, sm = smoothed, minSm = smoothed, hs = holdSum
        var head = queueHead, tail = queueTail, count = queueCount, counter = sampleCounter
        var bq = bandLimit
        var limited = 0, clipped = 0
        var peak = stats.peak
        var pos = 0
        while pos < frames {
            let room0 = Loudness.quarterSamples - blockFill % Loudness.quarterSamples
            let m = frames - pos < room0 ? frames - pos : room0
            var g = gain, step = gainStep, left = rampLeft
            var bsum = blockSum, csum = clipSum, qsum = quarterSum   // summed sample by sample, so the result never depends on how the render splits the audio
            for i in pos..<(pos + m) {
                if left > 0 { g += step; left -= 1; if left == 0 { g = gainTarget } }
                let x = buf[i]
                bsum += x * x; qsum += x * x
                let boosted = x * g
                var v = boosted
                let a = boosted < 0 ? -boosted : boosted
                if a > knee {   // soft clip: untouched up to the knee, then bent toward the ceiling
                    let y = knee + room * tanhf((a - knee) * invRoom)
                    v = boosted < 0 ? -y : y
                    clipped += 1
                }
                csum += v * v

                // Limiter: `r` is the ratio that would bring this sample to the ceiling; the window minimum of the last `l`
                // ratios (a monotonic queue) averaged over `l` (a running sum) is the gain at the delayed sample.
                let w = bq.run(v)
                let aw = w < 0 ? -w : w
                let r: Float = aw > ceiling ? ceiling / aw : 1
                while count > 0 {
                    let last = tail == 0 ? cap - 1 : tail - 1
                    if queueValue[last] >= r { tail = last; count -= 1 } else { break }
                }
                queueValue[tail] = r; queueIndex[tail] = counter
                tail += 1; if tail == cap { tail = 0 }
                count += 1
                while queueIndex[head] <= counter - l { head += 1; if head == cap { head = 0 }; count -= 1 }
                let minimum = queueValue[head]
                hs += Double(minimum) - Double(holds[cur])
                holds[cur] = minimum
                let target = Float(hs / Double(l))
                sm = target < sm ? target : sm + decay * (target - sm)
                let next = cur + 1 == l ? 0 : cur + 1
                let delayed = delayLine[next]
                delayLine[cur] = w
                cur = next
                counter += 1
                var out = delayed * sm
                out = out > ceiling ? ceiling : (out < ceilingNeg ? ceilingNeg : out)
                buf[i] = out

                if sm < limitedBelow { limited += 1 }
                if sm < minSm { minSm = sm }
                let ao = out < 0 ? -out : out
                if ao > peak { peak = ao }
            }
            gain = g; gainStep = step; rampLeft = left
            blockSum = bsum; clipSum = csum; quarterSum = qsum
            blockFill += m
            if blockFill % Loudness.quarterSamples == 0 {
                let quarter = quarterSum / Float(Loudness.quarterSamples)
                if quarter < quietestQuarter { quietestQuarter = quarter }
                quarterSum = 0
                if blockFill == Loudness.blockSamples { endBlock() }
            }
            pos += m
        }
        cursor = cur; smoothed = sm; holdSum = hs
        queueHead = head; queueTail = tail; queueCount = count; sampleCounter = counter
        bandLimit = bq
        stats.limitedSamples += limited; stats.clippedSamples += clipped; stats.peak = peak
        stats.totalSamples += frames
        let reduction = -20 * log10f(max(minSm, 1e-6))
        if reduction > stats.maxReductionDb { stats.maxReductionDb = reduction }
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

    #if DEBUG
    private static let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
    static func machToNs(_ t: UInt64) -> UInt64 { t &* UInt64(timebase.numer) / UInt64(timebase.denom) }
    #endif

    @_optimize(speed)
    func process(_ buf: UnsafeMutablePointer<Float>, frames: Int) {
        let generation = control.resetGeneration.load(ordering: .acquiring)
        if generation != seenGeneration { dsp.flush(); seenGeneration = generation }
        let statsReset = control.loudnessStatsReset.load(ordering: .acquiring)
        if statsReset != seenStatsReset {
            dsp.resetStats(); seenStatsReset = statsReset
            #if DEBUG
            control.renderNs.store(0, ordering: .relaxed); control.renderMaxNs.store(0, ordering: .relaxed)
            control.renderCalls.store(0, ordering: .relaxed); control.renderFrames.store(0, ordering: .relaxed)
            #endif
        }
        #if DEBUG
        control.chainCapture.append(UnsafePointer(buf), frames: frames, sampleRate: CompanionVoice.sampleRate)
        if control.loudnessBypass.load(ordering: .relaxed) != 0 { return }
        let t0 = mach_absolute_time()
        #endif
        dsp.process(buf, frames: frames)
        #if DEBUG
        let ns = Int(LoudnessState.machToNs(mach_absolute_time() &- t0))
        control.renderNs.wrappingIncrement(by: ns, ordering: .relaxed)
        if ns > control.renderMaxNs.load(ordering: .relaxed) { control.renderMaxNs.store(ns, ordering: .relaxed) }
        control.renderCalls.wrappingIncrement(ordering: .relaxed); control.renderFrames.wrappingIncrement(by: frames, ordering: .relaxed)
        #endif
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
