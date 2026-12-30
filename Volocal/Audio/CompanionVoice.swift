import AVFoundation
import AudioToolbox
import Atomics
import Foundation

// The companion voice (docs/ai/companion-voice-plan.md): a short comb resonance and a channel vocoder, whose two amounts
// either stay fixed or "breathe" on their own drifting sine waves. `CompanionStage` (comb + vocoder + pass-through, on the
// dry voice) is the audio unit; the DSP lives in plain structs so the Simulator tests can run it on buffers.

/// The numbers of plan 2.2 to 2.3. Nothing else in the app reads them.
enum CompanionVoice {
    static let sampleRate = 24_000.0
    /// 20 ms toggle ramp (plan 2.3).
    static let rampSamples = 480
    /// A sample at or above this magnitude, or within `hangoverSamples` after one, advances speech time (plan 2.3).
    static let speechThreshold: Float = 1e-4
    static let hangoverSamples = 2_400   // 100 ms

    /// Cap of the vocoder's level match. The prototype's global match needed 5.6x on speech and 6.4x on a pure tone, so the plan's 4
    /// made the vocoded part quieter than the approved sound (and the plan's own 1 dB level test unreachable); 16 only guards the
    /// start of speech after silence.
    static let vocoderGainCap: Float = 16
    static let combFixed: Float = 0.15, combPeak: Float = 0.30
    static let vocoderFixed: Float = 0.12, vocoderPeak: Float = 0.30
    /// Pass-through of the dry voice above 4 kHz: the vocoder's peak amount, constant in time.
    static let passFixed: Float = vocoderFixed, passBreathing: Float = vocoderPeak

    /// Breathing axes (plan 2.3): 0 comb, 1 vocoder. Base speed f (Hz), drift speed g (Hz), start phase (rad).
    static func baseHz(_ k: Int) -> Double { k == 0 ? 0.25 : 0.18 }
    static func driftHz(_ k: Int) -> Double { k == 0 ? 0.050 : 0.035 }
    static func startPhase(_ k: Int) -> Double { k == 0 ? 0 : 2.1 }
    static let driftDepth = 0.7

    static func fourCC(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }
    static func description(subType: String) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: fourCC(subType),
                                  componentManufacturer: fourCC("Vlcl"), componentFlags: 0, componentFlagsMask: 0)
    }
}

// MARK: - Shared flags

/// Everything the main thread and the units share. Every field is an atomic read once per render.
final class CompanionControl: @unchecked Sendable {
    let effectOn = ManagedAtomic<UInt8>(1)
    let breathing = ManagedAtomic<UInt8>(1)
    /// Incremented by the main thread; `CompanionStage` zeroes its state when it changes (plan 2.4).
    let resetGeneration = ManagedAtomic<UInt8>(0)

    func requestReset() { resetGeneration.wrappingIncrement(ordering: .releasing) }

    // The loudness stage (LoudnessStage.swift): the harness clears its counters by bumping `loudnessStatsReset`, the stage
    // publishes them once per render. Floats travel as their bit patterns.
    let loudnessStatsReset = ManagedAtomic<UInt8>(0)
    private let lSpeechBlocks = ManagedAtomic<Int>(0), lLimited = ManagedAtomic<Int>(0), lClipped = ManagedAtomic<Int>(0), lTotal = ManagedAtomic<Int>(0)
    private let lMaxReduction = ManagedAtomic<UInt32>(0), lMinGain = ManagedAtomic<UInt32>(0), lMaxGain = ManagedAtomic<UInt32>(0)
    private let lLevel = ManagedAtomic<UInt32>(0), lPeak = ManagedAtomic<UInt32>(0)
    #if DEBUG
    /// The loudness stage's input (the chain's output at unity level, 24 kHz), captured while a harness capture runs.
    let chainCapture = PostChainCapture(sampleRate: CompanionVoice.sampleRate)
    /// Harness: the loudness stage passes the audio through untouched (the A/B against the stage in the same session).
    let loudnessBypass = ManagedAtomic<UInt8>(0)
    /// Harness: what the stage's render cost since `loudnessStatsReset` (nanoseconds inside the stage, the worst call, calls, frames).
    let renderNs = ManagedAtomic<Int>(0), renderMaxNs = ManagedAtomic<Int>(0), renderCalls = ManagedAtomic<Int>(0), renderFrames = ManagedAtomic<Int>(0)
    #endif

    func publishLoudness(_ s: LoudnessStats) {
        lSpeechBlocks.store(s.speechBlocks, ordering: .relaxed); lLimited.store(s.limitedSamples, ordering: .relaxed)
        lClipped.store(s.clippedSamples, ordering: .relaxed); lTotal.store(s.totalSamples, ordering: .relaxed)
        lMaxReduction.store(s.maxReductionDb.bitPattern, ordering: .relaxed); lMinGain.store(s.minGainDb.bitPattern, ordering: .relaxed)
        lMaxGain.store(s.maxGainDb.bitPattern, ordering: .relaxed); lLevel.store(s.levelDb.bitPattern, ordering: .relaxed)
        lPeak.store(s.peak.bitPattern, ordering: .relaxed)
    }

    func loudnessSnapshot() -> LoudnessStats {
        var s = LoudnessStats()
        s.speechBlocks = lSpeechBlocks.load(ordering: .relaxed); s.limitedSamples = lLimited.load(ordering: .relaxed)
        s.clippedSamples = lClipped.load(ordering: .relaxed); s.totalSamples = lTotal.load(ordering: .relaxed)
        s.maxReductionDb = Float(bitPattern: lMaxReduction.load(ordering: .relaxed)); s.minGainDb = Float(bitPattern: lMinGain.load(ordering: .relaxed))
        s.maxGainDb = Float(bitPattern: lMaxGain.load(ordering: .relaxed)); s.levelDb = Float(bitPattern: lLevel.load(ordering: .relaxed))
        s.peak = Float(bitPattern: lPeak.load(ordering: .relaxed))
        return s
    }
}

// MARK: - Breathing

/// Integrates one breathing axis per sample of speech time: `dphi/dt = 2 pi f (1 + 0.7 sin(2 pi g t))`.
/// Sample number `c` (1-based) steps the phase with `t = (c - 1) / sampleRate`, so two units that integrate the same
/// counts get the same phase.
struct PhaseIntegrator {
    let axis: Int
    private(set) var count = 0
    private(set) var phi: Double

    init(axis: Int) { self.axis = axis; phi = CompanionVoice.startPhase(axis) }

    mutating func reset() { count = 0; phi = CompanionVoice.startPhase(axis) }

    /// One more counted sample.
    mutating func step() {
        let sr = CompanionVoice.sampleRate
        let t = Double(count) / sr
        phi += 2 * Double.pi * CompanionVoice.baseHz(axis) * (1 + CompanionVoice.driftDepth * sin(2 * Double.pi * CompanionVoice.driftHz(axis) * t)) / sr
        count += 1
    }

    /// `peak * (0.5 + 0.5 sin(phi))`, in [0, peak].
    func amount(peak: Float) -> Float { peak * Float(0.5 + 0.5 * sin(phi)) }
}

/// Speech time (plan 2.3): counts samples at or above 1e-4, and the 100 ms after one.
struct SpeechTimer {
    private(set) var hang = 0
    mutating func reset() { hang = 0 }
    /// Whether this sample advances speech time.
    mutating func counts(_ x: Float) -> Bool {
        if abs(x) >= CompanionVoice.speechThreshold { hang = CompanionVoice.hangoverSamples; return true }
        if hang > 0 { hang -= 1; return true }
        return false
    }
}

/// Moves a value linearly to a new target over 20 ms after `retarget()`.
struct AmountRamp {
    private(set) var last: Float = 0
    private var from: Float = 0
    private var remaining = 0

    mutating func retarget() { from = last; remaining = CompanionVoice.rampSamples }
    mutating func reset() { last = 0; from = 0; remaining = 0 }

    mutating func next(_ target: Float) -> Float {
        var out = target
        if remaining > 0 {
            out = target + (from - target) * Float(remaining) / Float(CompanionVoice.rampSamples)
            remaining -= 1
        }
        last = out
        return out
    }
}

// MARK: - DSP

/// A biquad (direct form 1, `Float`), the prototype's band-pass (constant skirt gain) and low-pass.
struct CompanionBiquad {
    var b0: Float = 0, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    static func bandPass(_ f: Double, q: Double, sr: Double) -> CompanionBiquad {
        let w = 2 * Double.pi * f / sr, a = sin(w) / (2 * q), c = cos(w), a0 = 1 + a
        return CompanionBiquad(b0: Float(a / a0), b1: 0, b2: Float(-a / a0), a1: Float(-2 * c / a0), a2: Float((1 - a) / a0))
    }
    static func lowPass(_ f: Double, q: Double, sr: Double) -> CompanionBiquad {
        let w = 2 * Double.pi * f / sr, a = sin(w) / (2 * q), c = cos(w), a0 = 1 + a
        return CompanionBiquad(b0: Float((1 - c) / 2 / a0), b1: Float((1 - c) / a0), b2: Float((1 - c) / 2 / a0), a1: Float(-2 * c / a0), a2: Float((1 - a) / a0))
    }

    @inline(__always)
    mutating func run(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
    mutating func clearState() { x1 = 0; x2 = 0; y1 = 0; y2 = 0 }
}

/// The per-sample part of `CompanionStage` (plan 2.2): comb, 16-band vocoder, 4 kHz pass-through and the mix. Allocates
/// its buffers once in `init`; `deallocate()` frees them.
struct CompanionDSP {
    static let combSamples = 120          // 5 ms at 24 kHz
    static let combFeedback: Float = 0.15
    static let bands = 16

    private let combBuffer: UnsafeMutablePointer<Float>
    private var combIndex = 0
    private let voiceBands: UnsafeMutablePointer<CompanionBiquad>
    private let carrierBands: UnsafeMutablePointer<CompanionBiquad>
    private let envelopes: UnsafeMutablePointer<Float>
    private var highSplit: CompanionBiquad
    private var carrierPhase = 0.0
    private var meanSquareVoice: Float = 0, meanSquareSum: Float = 0
    private var seeded = false
    private let attack: Float, release: Float, averaging: Float

    init() {
        let sr = CompanionVoice.sampleRate
        combBuffer = .allocate(capacity: Self.combSamples)
        combBuffer.initialize(repeating: 0, count: Self.combSamples)
        voiceBands = .allocate(capacity: Self.bands)
        carrierBands = .allocate(capacity: Self.bands)
        envelopes = .allocate(capacity: Self.bands)
        envelopes.initialize(repeating: 0, count: Self.bands)
        let ratio = pow(7500.0 / 150.0, 1.0 / Double(Self.bands - 1))
        for b in 0..<Self.bands {
            let f = 150.0 * pow(ratio, Double(b))
            (voiceBands + b).initialize(to: .bandPass(f, q: 6, sr: sr))
            (carrierBands + b).initialize(to: .bandPass(f, q: 6, sr: sr))
        }
        highSplit = .lowPass(4000, q: 0.7071067811865476, sr: sr)
        attack = Float(exp(-1 / (0.005 * sr)))
        release = Float(exp(-1 / (0.030 * sr)))
        averaging = Float(exp(-1 / (1.0 * sr)))
    }

    func deallocate() {
        combBuffer.deallocate(); voiceBands.deallocate(); carrierBands.deallocate(); envelopes.deallocate()
    }

    /// Zeroes every state (comb buffer, biquads, envelopes, RMS averages, carrier phase).
    mutating func reset() {
        for i in 0..<Self.combSamples { combBuffer[i] = 0 }
        combIndex = 0
        for b in 0..<Self.bands { voiceBands[b].clearState(); carrierBands[b].clearState(); envelopes[b] = 0 }
        highSplit.clearState()
        carrierPhase = 0
        meanSquareVoice = 0; meanSquareSum = 0
        seeded = false
    }

    /// `y = x (1 - aComb - aVoc) + comb aComb + voc aVoc + highs aPass`.
    @_optimize(speed)
    @inline(__always)
    mutating func process(_ x: Float, aComb: Float, aVoc: Float, aPass: Float) -> Float {
        // Comb: the wet part is what the buffer holds, then it takes the dry voice plus its own feedback.
        let wet = combBuffer[combIndex]
        combBuffer[combIndex] = x + wet * Self.combFeedback
        combIndex += 1
        if combIndex == Self.combSamples { combIndex = 0 }

        // Vocoder: band envelopes of the voice scale the same bands of a 110 Hz sawtooth.
        let carrier = Float(2 * (carrierPhase - (carrierPhase + 0.5).rounded(.down)))
        carrierPhase += 110.0 / CompanionVoice.sampleRate
        if carrierPhase >= 1 { carrierPhase -= 1 }
        var sum: Float = 0
        for b in 0..<Self.bands {
            let v = abs(voiceBands[b].run(x))
            let e = envelopes[b]
            let env = v > e ? attack * e + (1 - attack) * v : release * e + (1 - release) * v
            envelopes[b] = env
            sum += carrierBands[b].run(carrier) * env
        }
        if !seeded { meanSquareVoice = x * x; meanSquareSum = sum * sum; seeded = true }
        else {
            meanSquareVoice = averaging * meanSquareVoice + (1 - averaging) * x * x
            meanSquareSum = averaging * meanSquareSum + (1 - averaging) * sum * sum
        }
        let rmsSum = max(meanSquareSum.squareRoot(), 1e-4)
        let voc = sum * min(meanSquareVoice.squareRoot() / rmsSum, CompanionVoice.vocoderGainCap)

        let highs = x - highSplit.run(x)
        return x * (1 - aComb - aVoc) + wet * aComb + voc * aVoc + highs * aPass
    }
}

// MARK: - Per-render state of the two units

/// `CompanionStage`'s state and its per-buffer routine; the audio unit and the tests both drive it.
final class CompanionStageState {
    let control: CompanionControl
    private var dsp = CompanionDSP()
    private var comb = PhaseIntegrator(axis: 0), voc = PhaseIntegrator(axis: 1)
    private var timer = SpeechTimer()
    private var rampComb = AmountRamp(), rampVoc = AmountRamp(), rampPass = AmountRamp()
    private var seenGeneration: UInt8
    private var lastOn = true, lastBreathing = true, primed = false
    private var breathComb: Float = 0, breathVoc: Float = 0

    init(control: CompanionControl) {
        self.control = control
        seenGeneration = control.resetGeneration.load(ordering: .relaxed)
        refreshBreathing()
    }
    deinit { dsp.deallocate() }

    private func refreshBreathing() {
        breathComb = comb.amount(peak: CompanionVoice.combPeak)
        breathVoc = voc.amount(peak: CompanionVoice.vocoderPeak)
    }

    private func resetState() {
        dsp.reset(); comb.reset(); voc.reset(); timer.reset()
        refreshBreathing()
    }

    /// Processes `frames` samples in place.
    @_optimize(speed)
    func process(_ buf: UnsafeMutablePointer<Float>, frames: Int) {
        let generation = control.resetGeneration.load(ordering: .acquiring)
        if generation != seenGeneration { resetState(); seenGeneration = generation }
        let on = control.effectOn.load(ordering: .relaxed) != 0
        let breathing = control.breathing.load(ordering: .relaxed) != 0
        if !primed { lastOn = on; lastBreathing = breathing; primed = true }
        else if on != lastOn || breathing != lastBreathing {
            lastOn = on; lastBreathing = breathing
            rampComb.retarget(); rampVoc.retarget(); rampPass.retarget()
        }
        let tPass: Float = on ? (breathing ? CompanionVoice.passBreathing : CompanionVoice.passFixed) : 0
        for i in 0..<frames {
            let x = buf[i]
            if timer.counts(x) {
                comb.step(); voc.step()
                refreshBreathing()
            }
            let aComb = rampComb.next(on ? (breathing ? breathComb : CompanionVoice.combFixed) : 0)
            let aVoc = rampVoc.next(on ? (breathing ? breathVoc : CompanionVoice.vocoderFixed) : 0)
            let aPass = rampPass.next(tPass)
            let y = dsp.process(x, aComb: aComb, aVoc: aVoc, aPass: aPass)
            buf[i] = y
        }
    }

    /// Test seam: the unit's state in the plan's terms.
    var speechFrames: Int { comb.count }
    var generation: UInt8 { seenGeneration }
}

// MARK: - Audio units

/// Shared plumbing of the two effect units: one mono 24 kHz input bus, one output bus, in-place processing.
class CompanionUnitBase: AUAudioUnit {
    private var inputBusArray: AUAudioUnitBusArray!
    private var outputBusArray: AUAudioUnitBusArray!
    private let scratch = ScratchBox()
    /// Set before the engine starts; the render block calls it.
    var processor: ((UnsafeMutablePointer<Float>, Int) -> Void)?

    final class ScratchBox { var pointer: UnsafeMutablePointer<Float>?; var capacity = 0 }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: CompanionVoice.sampleRate, channels: 1, interleaved: false)!
        let input = try AUAudioUnitBus(format: format), output = try AUAudioUnitBus(format: format)
        input.maximumChannelCount = 1; output.maximumChannelCount = 1
        inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [input])
        outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
    }

    deinit { scratch.pointer?.deallocate() }

    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var channelCapabilities: [NSNumber]? { [1, 1] }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let frames = Int(maximumFramesToRender)
        if scratch.capacity < frames {
            scratch.pointer?.deallocate()
            scratch.pointer = .allocate(capacity: frames)
            scratch.pointer?.initialize(repeating: 0, count: frames)
            scratch.capacity = frames
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let box = scratch
        return { [unowned self] actionFlags, timestamp, frameCount, _, outputData, _, pullInputBlock in
            guard let pull = pullInputBlock else { return kAudioUnitErr_NoConnection }
            let frames = Int(frameCount)
            let list = UnsafeMutableAudioBufferListPointer(outputData)
            guard list.count >= 1 else { return kAudioUnitErr_FormatNotSupported }
            if list[0].mData == nil {
                guard let p = box.pointer, frames <= box.capacity else { return kAudioUnitErr_TooManyFramesToProcess }
                list[0].mData = UnsafeMutableRawPointer(p)
            }
            list[0].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
            let status = pull(actionFlags, timestamp, frameCount, 0, outputData)
            guard status == noErr, let raw = list[0].mData else { return status }
            let samples = raw.assumingMemoryBound(to: Float.self)
            if actionFlags.pointee.contains(.unitRenderAction_OutputIsSilence) {
                for i in 0..<frames { samples[i] = 0 }
                actionFlags.pointee.remove(.unitRenderAction_OutputIsSilence)
            }
            self.processor?(samples, frames)
            return noErr
        }
    }
}

final class CompanionStageUnit: CompanionUnitBase {
    static let subType = "cmpv"
    static let registered: Bool = {
        AUAudioUnit.registerSubclass(CompanionStageUnit.self, as: CompanionVoice.description(subType: subType), name: "Volocal: CompanionStage", version: 1)
        return true
    }()
}

/// The effect nodes of the companion voice, created once and retained (plan 2.6).
@MainActor
final class CompanionNodes {
    let control = CompanionControl()
    let stage: AVAudioUnitEffect
    let loudness: AVAudioUnitEffect
    private let stageState: CompanionStageState
    private let loudnessState: LoudnessState

    init?() {
        _ = CompanionStageUnit.registered
        _ = LoudnessUnit.registered
        let stageNode = AVAudioUnitEffect(audioComponentDescription: CompanionVoice.description(subType: CompanionStageUnit.subType))
        let loudNode = AVAudioUnitEffect(audioComponentDescription: CompanionVoice.description(subType: Loudness.subType))
        guard let s = stageNode.auAudioUnit as? CompanionStageUnit, let l = loudNode.auAudioUnit as? LoudnessUnit else { return nil }
        let ss = CompanionStageState(control: control), ls = LoudnessState(control: control)
        s.processor = { ss.process($0, frames: $1) }
        l.processor = { ls.process($0, frames: $1) }
        stage = stageNode; loudness = loudNode
        stageState = ss; loudnessState = ls
    }
}
