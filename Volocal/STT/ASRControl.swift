import Foundation
import AVFoundation
import os

/// What the STT processing loop needs from the ASR engine (FluidAudio's `StreamingEouAsrManager` in the app,
/// a fake in tests).
protocol AsrProcessing: Sendable {
    func process(_ buffer: AVAudioPCMBuffer) async throws
    func reset() async
}

/// Control flags shared between the EOU callback, `STTManager` (MainActor) and the processing task.
/// They never travel through the lossy `.bufferingNewest(8)` audio stream, so a lost marker can never
/// leave the ASR latched on `eouDetected` (R3-11).
final class ASRResetControl: @unchecked Sendable {
    private struct Flags {
        var eouAt: Double?
        var resetRequestedAt: Double?
    }
    private let flags = OSAllocatedUnfairLock(initialState: Flags())

    /// Called from the ASR's EOU callback (inside `process`). The loop resets right after `process` returns.
    func noteEOU() {
        let now = Self.nowMs()
        flags.withLock { $0.eouAt = $0.eouAt ?? now }
    }

    /// Explicit reset request (stop listening, restart). Applied before the next `process`.
    func requestReset() {
        let now = Self.nowMs()
        flags.withLock { $0.resetRequestedAt = $0.resetRequestedAt ?? now }
    }

    /// Returns the lag since the earliest pending reason and clears both flags, or nil when no reset is due.
    func takePendingReset() -> Double? {
        let now = Self.nowMs()
        return flags.withLock { f -> Double? in
            guard let at = [f.eouAt, f.resetRequestedAt].compactMap({ $0 }).min() else { return nil }
            f.eouAt = nil
            f.resetRequestedAt = nil
            return max(now - at, 0)
        }
    }

    var hasPendingReset: Bool { flags.withLock { $0.eouAt != nil || $0.resetRequestedAt != nil } }

    static func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
}

/// Serial ASR loop: audio buffers in order, with the reset applied by this task itself between buffers
/// (immediately after the EOU, before the next buffer, with no MainActor hop).
enum ASRLoop {
    static func run(
        stream: AsyncStream<AVAudioPCMBuffer>,
        asr: some AsrProcessing,
        control: ASRResetControl,
        onReset: @Sendable (Double) -> Void = { _ in },
        onError: @Sendable (Error) -> Void = { _ in }
    ) async {
        for await buffer in stream {
            guard !Task.isCancelled else { break }
            if let lag = control.takePendingReset() {
                await asr.reset()
                onReset(lag)
            }
            do {
                try await asr.process(buffer)
            } catch {
                onError(error)
            }
            // The EOU callback fires inside `process`; reset immediately, before the next buffer.
            if let lag = control.takePendingReset() {
                await asr.reset()
                onReset(lag)
            }
        }
    }
}
