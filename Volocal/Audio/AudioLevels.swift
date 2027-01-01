import Foundation
import AVFoundation
import Accelerate
import os

/// Input/output level meter shared between the real-time audio thread (writer) and the UI/harness (readers).
///
/// The audio thread only ever uses `withLockIfAvailable`: if a reader holds the lock the write is skipped
/// (and counted in `missedWrites`) rather than blocking the render thread. Readers take the lock briefly.
/// Levels are mapped from -60...-10 dBFS to 0...1 (`normalized(rms:)`).
final class AudioLevels: @unchecked Sendable {
    static let floorDB: Float = -60
    static let ceilingDB: Float = -10
    /// Target spacing of published input levels (sample time). Callbacks bigger than this are split into
    /// sub-blocks so a slow format (16 kHz VP, 64 ms per 1024 frames) still yields <= 50 ms level steps.
    static let subBlockSeconds = 0.02
    static let intervalRingSize = 512

    struct IntervalStats: Equatable {
        var count = 0
        var meanMs = 0.0
        var p95Ms = 0.0
        var maxMs = 0.0
    }

    struct Snapshot {
        var input: Float = 0
        var inputRMS: Float = 0
        var output: Float = 0
        var outputRMS: Float = 0
        var inputUpdates = 0
        var outputUpdates = 0
        var missedWrites = 0
        var callbacks = 0
    }

    private struct State {
        var snap = Snapshot()
        var lastCallbackSec: Double = 0
        var lastLevelSampleSec: Double = -1
        var levelSpacingSumMs = 0.0
        var levelSpacingMaxMs = 0.0
        var levelSpacingCount = 0
        var ring = [Float](repeating: 0, count: AudioLevels.intervalRingSize)
        var ringCount = 0
        var ringHead = 0
        var inputPeaks = PeakHoldRing()
        var outputPeaks = PeakHoldRing()
        /// First/last wall time the output was audible (RMS above `audibleRMS`) since `beginAudibleSpan()`; 0 = none.
        var audibleFirst: Double = 0
        var audibleLast: Double = 0
    }
    /// Output RMS that counts as audible speech for the audible-span measurement (-50 dBFS).
    static let audibleRMS: Float = 0.003
    private let state = OSAllocatedUnfairLock(initialState: State())

    // MARK: Math

    /// RMS of `count` samples (`vDSP_rmsqv`).
    static func rms(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var out: Float = 0
        vDSP_rmsqv(samples, 1, &out, vDSP_Length(count))
        return out
    }

    /// Linear RMS -> 0...1 via 20*log10, -60...-10 dB mapped linearly, clamped.
    static func normalized(rms: Float) -> Float {
        guard rms > 0, rms.isFinite else { return 0 }
        let db = 20 * log10f(rms)
        return min(max((db - floorDB) / (ceilingDB - floorDB), 0), 1)
    }

    /// The same map without the top clamp: above `ceilingDB` the value goes past 1. The loudness stage plays speech at `Loudness.outputTargetDb` (-5 dBFS,
    /// 1.1 on this map), where the clamped map cannot tell a level from the one 7 dB under it.
    static func normalizedUncapped(rms: Float) -> Float {
        guard rms > 0, rms.isFinite else { return 0 }
        return max((20 * log10f(rms) - floorDB) / (ceilingDB - floorDB), 0)
    }

    /// Number of equal sub-blocks a callback of `frames` at `sampleRate` is split into.
    static func subBlockCount(frames: Int, sampleRate: Double) -> Int {
        guard frames > 0, sampleRate > 0 else { return 0 }
        let target = max(sampleRate * subBlockSeconds, 1)
        return max(Int((Double(frames) / target).rounded()), 1)
    }

    /// Effective spacing of published level values (sample time) for a callback of `frames` at `sampleRate`.
    static func updateIntervalMs(frames: Int, sampleRate: Double) -> Double {
        let n = subBlockCount(frames: frames, sampleRate: sampleRate)
        guard n > 0 else { return 0 }
        return Double(frames) / Double(n) / sampleRate * 1000
    }

    // MARK: Writers (audio thread)

    /// Publishes one sub-block's RMS. `sampleTimeSec` is the sub-block's start in sample time.
    func publishInput(rms: Float, gateRMS: Float? = nil, sampleTimeSec: Double, wallSec: Double = CFAbsoluteTimeGetCurrent()) {
        let ok: Bool? = state.withLockIfAvailable { s in
            s.snap.inputRMS = rms
            s.snap.input = Self.normalized(rms: rms)
            s.snap.inputUpdates &+= 1
            s.inputPeaks.record(Self.normalizedUncapped(rms: gateRMS ?? rms), at: wallSec)   // the gate compares levels with the output's: neither saturates at the map's top
            if s.lastLevelSampleSec >= 0 {
                let gap = (sampleTimeSec - s.lastLevelSampleSec) * 1000
                if gap > 0, gap < 1000 {
                    s.levelSpacingSumMs += gap
                    s.levelSpacingMaxMs = max(s.levelSpacingMaxMs, gap)
                    s.levelSpacingCount += 1
                }
            }
            s.lastLevelSampleSec = sampleTimeSec
            return true
        }
        if ok == nil { state.withLockIfAvailable { $0.snap.missedWrites &+= 1 } }
    }

    /// Records one tap callback arrival (wall clock) for the callback-interval statistics.
    func noteCallback(atSec now: Double) {
        _ = state.withLockIfAvailable { s in
            s.snap.callbacks &+= 1
            if s.lastCallbackSec > 0 {
                let ms = Float((now - s.lastCallbackSec) * 1000)
                s.ring[s.ringHead] = ms
                s.ringHead = (s.ringHead + 1) % Self.intervalRingSize
                s.ringCount = min(s.ringCount + 1, Self.intervalRingSize)
            }
            s.lastCallbackSec = now
        }
    }

    /// Output (TTS) level; AU02 drives it playback-synchronously.
    func publishOutput(rms: Float, wallSec: Double = CFAbsoluteTimeGetCurrent()) {
        _ = state.withLockIfAvailable { s in
            s.snap.outputRMS = rms
            s.snap.output = Self.normalized(rms: rms)
            s.outputPeaks.record(Self.normalizedUncapped(rms: rms), at: wallSec)
            s.snap.outputUpdates &+= 1
            if rms > Self.audibleRMS {
                if s.audibleFirst == 0 { s.audibleFirst = wallSec - 1 / OutputLevelMeter.publishHz }
                s.audibleLast = wallSec
            }
        }
    }

    /// Starts a new audible-span measurement (TTS `speak`): audible time excludes synthesis start latency.
    func beginAudibleSpan() { state.withLock { $0.audibleFirst = 0; $0.audibleLast = 0 } }

    /// True once output was audible (RMS above `audibleRMS`) since `beginAudibleSpan()`.
    var audibleSpanStarted: Bool { state.withLock { $0.audibleFirst != 0 } }

    /// Milliseconds from the first to the last audible output window since `beginAudibleSpan()`.
    var audibleSpanMs: Double { state.withLock { $0.audibleFirst == 0 ? 0 : ($0.audibleLast - $0.audibleFirst) * 1000 } }

    /// Forces the output level to silence from a non-audio thread (playback stopped / engine down).
    func clearOutput() {
        state.withLock { s in
            s.snap.outputRMS = 0
            s.snap.output = 0
        }
    }

    // MARK: Readers

    var input: Float { state.withLock { $0.snap.input } }
    var output: Float { state.withLock { $0.snap.output } }
    /// Peak-hold of the input level (the map, not capped at 1) over the trailing `window` seconds ending at `now`.
    func inputPeak(window: Double, at now: Double = CFAbsoluteTimeGetCurrent()) -> Float {
        state.withLock { $0.inputPeaks.peak(window: window, at: now) }
    }
    /// Peak-hold of the output (TTS) level (the map, not capped at 1) over the trailing `window` seconds ending at `now`.
    func outputPeak(window: Double, at now: Double = CFAbsoluteTimeGetCurrent()) -> Float {
        state.withLock { $0.outputPeaks.peak(window: window, at: now) }
    }
    /// The newest output meter level (what is playing now), nil when a reader holds the lock.
    func outputNowIfAvailable() -> Float? { state.withLockIfAvailable { $0.snap.output } }
    /// Output peak-hold for the audio thread: nil when a reader holds the lock (the caller keeps its last value).
    func outputPeakIfAvailable(window: Double, at now: Double) -> Float? {
        state.withLockIfAvailable { $0.outputPeaks.peak(window: window, at: now) }
    }
    /// Gate measurement (A02b): the input moment in the trailing `window` that best clears the gate, with the output
    /// peak-held over `hold` seconds before that same moment (see `PeakHoldRing.alignedPeak`).
    func alignedGateLevels(window: Double, hold: Double, margin: Float, floor: Float,
                           at now: Double = CFAbsoluteTimeGetCurrent()) -> (input: Float, output: Float) {
        state.withLock { $0.inputPeaks.alignedPeak(against: $0.outputPeaks, window: window, hold: hold, margin: margin, floor: floor, at: now) }
    }
    /// Near-end measure (see `PeakHoldRing.alignedRun`).
    func alignedNearEnd(window: Double, hold: Double, margin: Float, floor: Float,
                        at now: Double = CFAbsoluteTimeGetCurrent()) -> (above: Int, buckets: Int) {
        state.withLock { $0.inputPeaks.alignedRun(against: $0.outputPeaks, window: window, hold: hold, margin: margin, floor: floor, at: now) }
    }
    /// Echo-return sample (see `EchoReturnEstimator`): the mic and the output, both peak-held over the `hold` before
    /// the newest complete mic bucket. Peak against peak: one mic bucket against the held output would fall into the
    /// gaps between syllables and read the echo far quieter than it arrives.
    func echoSample(hold: Double, at now: Double = CFAbsoluteTimeGetCurrent()) -> (bucket: Int, input: Float, output: Float)? {
        state.withLock { s in
            guard let last = s.inputPeaks.lastCompleteBucket(at: now) else { return nil }
            let at = (Double(last.bucket) + 0.5) * PeakHoldRing.bucketSeconds
            return (last.bucket, s.inputPeaks.peak(window: hold, at: at), s.outputPeaks.peak(window: hold, at: at))
        }
    }
    /// DEBUG harness (`level_trace`): mic and output level per 25 ms bucket over the last `seconds`, oldest first (-1 = none).
    func trace(seconds: Double, at now: Double = CFAbsoluteTimeGetCurrent()) -> (input: [Float], output: [Float]) {
        state.withLock { s in
            let hi = Int((now / PeakHoldRing.bucketSeconds).rounded(.down))
            let n = min(Int(seconds / PeakHoldRing.bucketSeconds), PeakHoldRing.bucketCount - 1)
            let range = (hi - n)...hi
            return (range.map { s.inputPeaks.value(bucket: $0) ?? -1 }, range.map { s.outputPeaks.value(bucket: $0) ?? -1 })
        }
    }
    var snapshot: Snapshot { state.withLock { $0.snap } }

    /// Wall-clock gap between consecutive tap callbacks.
    var callbackIntervals: IntervalStats {
        state.withLock { s in
            guard s.ringCount > 0 else { return IntervalStats() }
            let vals = Array(s.ring[0..<s.ringCount]).sorted()
            let mean = vals.reduce(0, +) / Float(vals.count)
            let p95 = vals[min(Int(Double(vals.count - 1) * 0.95), vals.count - 1)]
            return IntervalStats(count: vals.count, meanMs: Double(mean), p95Ms: Double(p95), maxMs: Double(vals.last ?? 0))
        }
    }

    /// Sample-time spacing of published level values: (mean, max) in ms.
    var levelSpacingMs: (mean: Double, max: Double) {
        state.withLock { s in
            (s.levelSpacingCount > 0 ? s.levelSpacingSumMs / Double(s.levelSpacingCount) : 0, s.levelSpacingMaxMs)
        }
    }

    /// Clears the INPUT statistics (new input tap install). Output meter fields survive: the output tap has its
    /// own lifetime and a mic restart must not blank the speaker level.
    func reset() {
        state.withLock { s in
            let out = (s.snap.output, s.snap.outputRMS, s.snap.outputUpdates)
            s = State()
            (s.snap.output, s.snap.outputRMS, s.snap.outputUpdates) = out
        }
    }
}

/// Output RMS meter fed by the output tap (audio thread). Accumulates sum of squares and publishes one RMS per
/// `1/publishHz` seconds of audio, so the published level is the true RMS of the audio that just played,
/// whatever block size the tap delivers (larger blocks are split into windows). Not thread-safe: one tap, one
/// thread. Allocation-free.
final class OutputLevelMeter {
    static let publishHz = 30.0
    private let levels: AudioLevels
    private let hz: Double
    private var sumSquares: Double = 0
    private var accumulated = 0
    /// While true the tap block is not metered (the inaudible AEC priming signal is not speech).
    private let muted = OSAllocatedUnfairLock(initialState: false)
    func setMuted(_ m: Bool) { muted.withLock { $0 = m } }

    init(levels: AudioLevels, publishHz: Double = OutputLevelMeter.publishHz) {
        self.levels = levels
        hz = max(publishHz, 1)
    }

    /// Frames per published level at `sampleRate`.
    static func windowFrames(sampleRate: Double, hz: Double = publishHz) -> Int {
        max(Int(sampleRate / max(hz, 1)), 1)
    }

    /// Feeds one tap block of mono samples (channel 0).
    func process(_ samples: UnsafePointer<Float>, frames: Int, sampleRate: Double) {
        guard frames > 0, sampleRate > 0 else { return }
        if muted.withLock({ $0 }) { sumSquares = 0; accumulated = 0; levels.publishOutput(rms: 0); return }
        let window = Self.windowFrames(sampleRate: sampleRate, hz: hz)
        var offset = 0
        while offset < frames {
            let take = min(window - accumulated, frames - offset)
            var ss: Float = 0
            vDSP_svesq(samples + offset, 1, &ss, vDSP_Length(take))
            sumSquares += Double(ss)
            accumulated += take
            offset += take
            if accumulated >= window {
                levels.publishOutput(rms: Float((sumSquares / Double(accumulated)).squareRoot()))
                sumSquares = 0
                accumulated = 0
            }
        }
    }
}

/// A buffer on loan from an `AudioBufferPool`. The slot returns to the pool in `deinit`, i.e. when the last
/// reference disappears: after the consumer finished it, or when `AsyncStream(.bufferingNewest)` dropped it.
/// A slot can therefore never be overwritten while anything still references it.
final class PooledAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    private let pool: AudioBufferPool?
    private let slot: Int

    /// Standalone (non-pooled) wrapper, e.g. harness-injected audio and tests.
    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer; pool = nil; slot = -1
    }

    fileprivate init(buffer: AVAudioPCMBuffer, pool: AudioBufferPool, slot: Int) {
        self.buffer = buffer; self.pool = pool; self.slot = slot
    }

    /// Appends `source` after the frames already present. False when it does not fit (nothing is written).
    /// Only the producer that leased this slot may call it, before handing the lease to the consumer.
    @discardableResult
    func append(_ source: AVAudioPCMBuffer) -> Bool {
        let have = Int(buffer.frameLength), add = Int(source.frameLength)
        guard have + add <= Int(buffer.frameCapacity),
              let s = source.floatChannelData, let d = buffer.floatChannelData else { return false }
        for ch in 0..<min(Int(buffer.format.channelCount), Int(source.format.channelCount)) {
            (d[ch] + have).update(from: s[ch], count: add)
        }
        buffer.frameLength = AVAudioFrameCount(have + add)
        return true
    }

    /// Same as `append(_:)` but straight from a render-thread `AudioBufferList` (planar float32); no allocation.
    @discardableResult
    func append(abl: UnsafeMutableAudioBufferListPointer, frames add: Int) -> Bool {
        let have = Int(buffer.frameLength)
        guard have + add <= Int(buffer.frameCapacity), let d = buffer.floatChannelData else { return false }
        for ch in 0..<min(Int(buffer.format.channelCount), abl.count) {
            guard let src = abl[ch].mData?.assumingMemoryBound(to: Float.self) else { return false }
            (d[ch] + have).update(from: src, count: add)
        }
        buffer.frameLength = AVAudioFrameCount(have + add)
        return true
    }

    var frames: Int { Int(buffer.frameLength) }

    deinit { pool?.release(slot) }
}

/// Preallocated pool of PCM buffers for ONE format with a free-list. Never an overwriting ring: when empty,
/// `acquire()` returns nil and the caller drops the NEWEST buffer and counts it.
final class AudioBufferPool: @unchecked Sendable {
    static let defaultSlots = 12
    static let defaultFrameCapacity: AVAudioFrameCount = 8192

    let sampleRate: Double
    let channelCount: Int
    let frameCapacity: Int
    let slotCount: Int
    private let slots: [AVAudioPCMBuffer]
    private let freeList: OSAllocatedUnfairLock<[Int]>

    init?(format: AVAudioFormat, slotCount: Int = defaultSlots, frameCapacity: AVAudioFrameCount = defaultFrameCapacity) {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { return nil }
        var made: [AVAudioPCMBuffer] = []
        made.reserveCapacity(slotCount)
        for _ in 0..<slotCount {
            guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else { return nil }
            made.append(b)
        }
        slots = made
        self.slotCount = slotCount
        self.frameCapacity = Int(frameCapacity)
        sampleRate = format.sampleRate
        channelCount = Int(format.channelCount)
        var free = [Int]()
        free.reserveCapacity(slotCount)
        free.append(contentsOf: (0..<slotCount).reversed())
        freeList = OSAllocatedUnfairLock(initialState: free)
    }

    var freeCount: Int { freeList.withLock { $0.count } }

    /// True when a buffer of `format`/`frames` fits this pool without reallocation.
    func fits(sampleRate: Double, channels: Int, frames: Int) -> Bool {
        self.sampleRate == sampleRate && channelCount == channels && frames <= frameCapacity
    }

    var formatDescription: String { "\(Int(sampleRate))Hz/\(channelCount)ch/f32 x\(slotCount)x\(frameCapacity)" }

    /// Copies `source` into a free slot. Nil when the pool is empty (caller drops and counts).
    func lease(copying source: AVAudioPCMBuffer) -> PooledAudio? {
        let idx: Int? = freeList.withLock { $0.popLast() }
        guard let i = idx else { return nil }
        let dst = slots[i]
        let frames = Int(source.frameLength)
        dst.frameLength = AVAudioFrameCount(frames)
        if let s = source.floatChannelData, let d = dst.floatChannelData {
            for ch in 0..<min(channelCount, Int(source.format.channelCount)) {
                d[ch].update(from: s[ch], count: frames)
            }
        }
        return PooledAudio(buffer: dst, pool: self, slot: i)
    }

    /// An empty leased slot (`frameLength == 0`) to accumulate into with `PooledAudio.append`.
    func leaseEmpty() -> PooledAudio? {
        let idx: Int? = freeList.withLock { $0.popLast() }
        guard let i = idx else { return nil }
        slots[i].frameLength = 0
        return PooledAudio(buffer: slots[i], pool: self, slot: i)
    }

    fileprivate func release(_ slot: Int) {
        freeList.withLock { $0.append(slot) }
    }
}


/// Audible span of the SOURCE audio handed to the player (same 1/30 s windows and threshold as the output tap), so a
/// spoken duration can be judged against the audio's own audible length (TTS leading/trailing silence excluded).
struct AudibleSpanTracker {
    private let windowFrames: Int
    private let windowSeconds: Double
    private var sumSquares: Double = 0
    private var inWindow = 0
    private var index = 0
    private var first = -1
    private var last = -1

    init(sampleRate: Double, hz: Double = OutputLevelMeter.publishHz) {
        windowFrames = OutputLevelMeter.windowFrames(sampleRate: sampleRate, hz: hz)
        windowSeconds = Double(windowFrames) / max(sampleRate, 1)
    }

    mutating func feed(_ samples: [Float]) {
        for x in samples {
            sumSquares += Double(x * x)
            inWindow += 1
            if inWindow == windowFrames {
                if Float((sumSquares / Double(inWindow)).squareRoot()) > AudioLevels.audibleRMS {
                    if first < 0 { first = index }
                    last = index
                }
                index += 1; sumSquares = 0; inWindow = 0
            }
        }
    }

    /// Milliseconds from the first to the last audible window (inclusive); 0 when nothing was audible.
    var spanMs: Double { first < 0 ? 0 : Double(last - first + 1) * windowSeconds * 1000 }
}
