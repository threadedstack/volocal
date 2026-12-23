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
/// They never travel through the lossy `.bufferingNewest` audio stream, so a lost marker can never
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

private let logger = VLog.logger("stt")

/// Serial ASR loop: audio buffers in order, with the reset applied by this task itself between buffers
/// (immediately after the EOU, before the next buffer, with no MainActor hop).
enum ASRLoop {
    static func run(
        stream: AsyncStream<PooledAudio>,
        asr: some AsrProcessing,
        control: ASRResetControl,
        onReset: @Sendable (Double) -> Void = { _ in },
        onError: @Sendable (Error) -> Void = { _ in },
        vad: VADGateControl? = nil,
        holdOpen: @Sendable () -> Bool = { false }
    ) async {
        var gate = EnergyVADGate<PooledAudio>()
        var wasGating = false
        var loggedBypass = false
        for await item in stream {
            guard !Task.isCancelled else { break }
            if let lag = control.takePendingReset() {
                await asr.reset()
                onReset(lag)
            }
            // X04: energy gate. Off = every chunk goes to the ASR, exactly as before.
            var feed = [item]
            if let vad, vad.enabled {
                if !wasGating { gate.reset(); wasGating = true; logger.info("[stt] vad gate on") }
                let out = holdOpen() ? gate.hold(item)
                                     : gate.feed(item, rms: Self.rms(item.buffer), durationSec: Self.duration(item.buffer))
                vad.note(gated: true, processed: out.forward.count > 0 ? 1 : 0, opened: out.reset)
                if out.reset { await asr.reset(); logger.info("[stt] vad open preroll=\(out.forward.count - 1) floor=\(gate.noiseFloor)") }
                feed = out.forward
            } else if let vad {
                if wasGating { wasGating = false; gate.reset(); logger.info("[stt] vad gate off aecActive=\(vad.aecActive) wanted=\(vad.wanted)") }
                else if vad.wanted && !vad.aecActive && !loggedBypass { loggedBypass = true; logger.info("[stt] vad gate bypassed: aecActive=false") }
                vad.note(gated: false, processed: 1, opened: false)
            }
            for chunk in feed {
                do {
                    try await asr.process(chunk.buffer)
                } catch {
                    onError(error)
                }
            }
            // The EOU callback fires inside `process`; reset immediately, before the next buffer.
            if let lag = control.takePendingReset() {
                await asr.reset()
                onReset(lag)
            }
        }
    }

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let d = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        return AudioLevels.rms(d[0], count: Int(buffer.frameLength))
    }

    static func duration(_ buffer: AVAudioPCMBuffer) -> Double {
        let sr = buffer.format.sampleRate
        return sr > 0 ? Double(buffer.frameLength) / sr : 0
    }
}

/// When the end-of-turn silence rule (S05, `voice.eouDebounceMs`) may finalize an utterance. It only applies while the
/// app is plainly listening: not while the assistant speaks or reasons, not inside the echo tail after playback, and
/// not for an utterance that began in any of those (the assistant's own voice leaking into the mic, a barge-in).
/// Those utterances end exactly as before the silence rule existed, on the model's own EOU, so the A02b barge-in gate
/// and EchoGuard see the same text boundaries.
struct SilenceArmingRule {
    /// Whether the silence rule must treat an utterance as "began during speech" (never silence-ended). A voice the level
    /// gate already confirmed as a barge-in is the user's, so it is not.
    static func startedDuringSpeech(_ during: Bool, bargeConfirmed: Bool) -> Bool { during && !bargeConfirmed }
    static func armed(listening: Bool, playbackActive: Bool, msSincePlaybackEnd: Double?, utteranceStartedDuringSpeech: Bool,
                      tailMs: Double = EchoGuard.tailMs) -> Bool {
        guard listening, !playbackActive, !utteranceStartedDuringSpeech else { return false }
        if let ms = msSincePlaybackEnd, ms <= tailMs { return false }
        return true
    }
}

/// Thread-safe inputs of `SilenceArmingRule`: the pipeline phase and the utterance flag come from the MainActor, the
/// playback state from the audio bridge; the ASR reads it per buffer.
final class SilenceArming: @unchecked Sendable {
    private struct S { var listening = false; var duringSpeech = false }
    private let state = OSAllocatedUnfairLock(initialState: S())
    private let bridge = OSAllocatedUnfairLock<AudioBridge?>(initialState: nil)

    func attach(_ b: AudioBridge) { bridge.withLock { $0 = b } }
    /// Pipeline phase is `.listening` (not idle, processing or speaking).
    func setListening(_ v: Bool) { state.withLock { $0.listening = v } }
    /// The utterance in progress began during/just after the assistant's speech (cleared when it ends).
    func setUtteranceDuringSpeech(_ v: Bool) { state.withLock { $0.duringSpeech = v } }

    /// The energy gate stays open while the assistant plays and through the echo tail after it.
    static func holdsGate(playbackActive: Bool, msSincePlaybackEnd: Double?, tailMs: Double = EchoGuard.tailMs) -> Bool {
        if playbackActive { return true }
        if let ms = msSincePlaybackEnd { return ms >= 0 && ms <= tailMs }
        return false
    }

    func playbackHoldsGate(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        let (speaking, endAt) = bridge.withLock { b in (b?.isSpeaking ?? false, b?.lastPlaybackEndAt ?? 0) }
        return Self.holdsGate(playbackActive: speaking, msSincePlaybackEnd: endAt > 0 ? (now - endAt) * 1000 : nil)
    }

    func isArmed(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        let s = state.withLock { $0 }
        let (speaking, endAt) = bridge.withLock { b in (b?.isSpeaking ?? false, b?.lastPlaybackEndAt ?? 0) }
        return SilenceArmingRule.armed(listening: s.listening, playbackActive: speaking,
                                       msSincePlaybackEnd: endAt > 0 ? (now - endAt) * 1000 : nil,
                                       utteranceStartedDuringSpeech: s.duringSpeech)
    }
}
