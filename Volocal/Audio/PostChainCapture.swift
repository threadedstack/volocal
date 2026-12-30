import AVFoundation
import Atomics
import Foundation

/// The post-chain capture (plan 2.6): the main mixer's channel 0, written by the output tap on the audio thread, read by
/// the harness. One 64-bit word holds the capture generation (high 16 bits) and the write index (low 48 bits); the tap
/// publishes with a compare-exchange against the word it read, so a `start` that lands meanwhile drops the callback's
/// samples. The buffer (60 s at the tap rate) is allocated once.
final class PostChainCapture: @unchecked Sendable {
    static let seconds = 60
    /// The rate of the buffers the tap actually delivered (the mixer reports a rate at install time that the hardware can change).
    var sampleRate: Double { Double(rateHz.load(ordering: .relaxed)) }
    private let rateHz: ManagedAtomic<UInt32>
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let word = ManagedAtomic<UInt64>(0)
    private let on = ManagedAtomic<Bool>(false)
    private var generation: UInt16 = 0   // main thread only

    private static let indexMask: UInt64 = (1 << 48) - 1

    init(sampleRate: Double) {
        rateHz = ManagedAtomic(UInt32(sampleRate))
        capacity = Int(max(sampleRate, 48_000)) * Self.seconds
        buffer = .allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
    }
    deinit { buffer.deallocate() }

    /// Publishes (generation + 1, index 0), then arms the tap.
    func start() {
        generation &+= 1
        word.store(UInt64(generation) << 48, ordering: .releasing)
        on.store(true, ordering: .releasing)
    }

    /// Audio thread: appends channel 0 of one tap callback.
    func append(_ samples: UnsafePointer<Float>, frames: Int, sampleRate rate: Double) {
        guard on.load(ordering: .acquiring) else { return }
        rateHz.store(UInt32(rate), ordering: .relaxed)
        let w = word.load(ordering: .acquiring)
        let index = Int(w & Self.indexMask)
        let n = min(frames, capacity - index)
        guard n > 0 else { return }
        (buffer + index).update(from: samples, count: n)
        _ = word.compareExchange(expected: w, desired: (w & ~Self.indexMask) | UInt64(index + n), ordering: .releasing)
    }

    /// Clears the flag, reads the published word and copies what the current generation holds (no wait).
    func stop() -> [Float] {
        on.store(false, ordering: .releasing)
        let w = word.load(ordering: .acquiring)
        guard UInt16(truncatingIfNeeded: w >> 48) == generation else { return [] }
        let n = min(Int(w & Self.indexMask), capacity)
        return Array(UnsafeBufferPointer(start: buffer, count: n))
    }

    /// Whether the last `seconds` of the running capture are all below `floor` (the chain has drained its tail).
    func isQuiet(lastSeconds seconds: Double, floor: Float = 1e-3) -> Bool {
        let w = word.load(ordering: .acquiring)
        guard UInt16(truncatingIfNeeded: w >> 48) == generation else { return true }
        let n = Int(seconds * sampleRate), end = min(Int(w & Self.indexMask), capacity)
        guard end >= n else { return false }
        for i in (end - n)..<end where abs(buffer[i]) >= floor { return false }
        return true
    }

    /// The captured samples converted to `format` (24 kHz mono), or as they are when the rates match.
    static func convert(_ samples: [Float], from rate: Double, to format: AVAudioFormat) -> [Float] {
        guard !samples.isEmpty, rate != format.sampleRate,
              let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: format),
              let src = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return samples }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue   // the measurement must not add its own roll-off below Nyquist
        src.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let outCapacity = AVAudioFrameCount(Double(samples.count) * format.sampleRate / rate) + 1024
        guard let dst = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outCapacity) else { return samples }
        var supplied = false
        var error: NSError?
        converter.convert(to: dst, error: &error) { _, status in
            if supplied { status.pointee = .endOfStream; return nil }
            supplied = true; status.pointee = .haveData; return src
        }
        guard error == nil else { return samples }
        return Array(UnsafeBufferPointer(start: dst.floatChannelData![0], count: Int(dst.frameLength)))
    }
}
