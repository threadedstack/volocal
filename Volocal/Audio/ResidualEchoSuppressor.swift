import Foundation

/// Residual echo suppressor on the post-AEC mic path. The voice-processing canceller removes the assistant's voice
/// from the mic, but while the assistant speaks it lets low-level bursts through
/// (-45 to -25 dBFS, 150 to 550 Hz, uncorrelated with the played signal: measured on the iPhone) that the barge-in gate,
/// the recogniser and the level meter then read as someone talking. While the assistant is speaking, a 10 ms block of
/// the mic passes only when it reaches what the barge-in gate asks of a voice (`BargeGate.threshold`: the floor, raised
/// to the held output level minus the margin); every other block is faded out (1 ms ramps) of what the recogniser and the published
/// mic level read. The barge-in gate's own detectors (`PeakHoldRing`s, `EchoReturnEstimator`) keep reading the block as
/// the canceller delivered it, so ducking and the calibrated gate work as before.
///
/// The reference is the output level, not a delay: the output meter's peak-held level over `holdSeconds` before the
/// block is what `PeakHoldRing.alignedPeak` compares the mic with.
struct ResidualEchoSuppressor {
    struct Settings: Equatable {
        var floor: Float = 0.15
        var margin: Float = 0.15
        var holdSeconds = 0.35
    }

    /// Linear fade length. Shorter than the 10 ms block, so a decision made on a block applies to all of it.
    static let fadeSeconds = 0.001

    private(set) var gain: Float = 1
    mutating func reset() { gain = 1 }

    /// The level a mic block must reach to pass, nil while nothing plays (everything passes).
    static func threshold(held: Float, queued: Bool, audibleNow: Bool = false, settings: Settings) -> Float? {
        guard queued || audibleNow else { return nil }
        return max(settings.floor, held - settings.margin)
    }

    /// One mic block (`level` is its measured level on the 0...1 map): fades it out or passes it, in place.
    /// Returns whether the block was changed.
    @discardableResult
    mutating func process(_ block: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double, level: Float, threshold: Float?) -> Bool {
        let pass = threshold.map { level >= $0 } ?? true
        let step = Float(1 / max(sampleRate * Self.fadeSeconds, 1))
        if pass {
            if gain >= 1 { return false }
            for i in 0..<frames { gain = min(gain + step, 1); block[i] *= gain }
        } else {
            for i in 0..<frames { gain = max(gain - step, 0); block[i] *= gain }
        }
        return true
    }
}
