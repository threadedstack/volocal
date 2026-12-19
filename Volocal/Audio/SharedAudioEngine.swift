import Foundation
import AVFoundation
import Accelerate
import os

private let logger = VLog.logger("audio")

/// Shared state between MainActor and the real-time audio thread.
/// `inputContinuation` and `isSpeaking` are guarded by an unfair lock; the level fields are single-word
/// diagnostics written by the audio thread and only read by the DEBUG harness.
final class AudioBridge: @unchecked Sendable {
    private struct Guarded {
        var isSpeaking = false
        var inputContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
    }
    private let guarded = OSAllocatedUnfairLock(initialState: Guarded())

    /// Speaking gate: true while TTS is playing.
    var isSpeaking: Bool {
        get { guarded.withLock { $0.isSpeaking } }
        set { guarded.withLock { $0.isSpeaking = newValue } }
    }

    /// STT buffer continuation: set by STTManager on MainActor, yielded from the audio thread.
    var inputContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation? {
        get { guarded.withLock { $0.inputContinuation } }
        set { guarded.withLock { $0.inputContinuation = newValue } }
    }

    /// Yields to the STT stream (audio thread). Holds the lock only to read the continuation.
    func yieldInput(_ buffer: AVAudioPCMBuffer) {
        let c = guarded.withLock { $0.inputContinuation }
        c?.yield(buffer)
    }

    /// DEBUG harness: when true the mic tap drops buffers so injected audio is the only STT input.
    var micMuted: Bool = false

    /// Last mic-tap buffer RMS, tap callback count and last output (TTS) buffer RMS.
    /// Written from the audio thread, read by the DEBUG harness `audio_levels` recorder.
    var inputRMS: Float = 0
    var inputTapCount: Int = 0
    var outputRMS: Float = 0
    var outputBuffersScheduled: Int = 0

    static func rms(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var out: Float = 0
        vDSP_rmsqv(samples, 1, &out, vDSP_Length(count))
        return out
    }
}

/// Single shared AVAudioEngine for both STT input and TTS output.
/// VP (Voice Processing) is enabled when input capture starts, providing hardware AEC.
///
/// Playback rules (A02a):
/// - `stopPlayback()` never calls `play()`: `AVAudioPlayerNode.play()` on a non-running engine raises an
///   uncatchable NSException. The only places that call `play()` are `ensurePlayerPlaying()`, which refuses to
///   run unless the engine is running, reached from `restartEngine` and from `scheduleTTSBuffer`.
/// - Every scheduled buffer carries the `playbackEpoch`; completions from an older epoch are ignored.
/// - Engine restarts are serialized (`isReconfiguring`), coalesced (150 ms debounce) and idempotent for taps.
@MainActor
final class SharedAudioEngine: ObservableObject {
    enum MicPermission: String { case undetermined, granted, denied }

    @Published var isRunning: Bool = false
    @Published var error: String?
    /// True when hardware echo cancellation (voice processing) is active on the live engine.
    @Published private(set) var aecActive: Bool = false
    @Published private(set) var micPermission: MicPermission = .undetermined

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var queuedBuffers = 0
    private var inputCaptureActive = false
    private var inputTapInstalled = false
    /// VP was successfully enabled on the engine's IO nodes (it stays enabled after capture ends).
    private var vpEnabled = false

    /// Bumped by `stopPlayback()`; completion handlers captured under an older epoch are ignored.
    private(set) var playbackEpoch = 0
    /// Playback rate (AU02 time-pitch); used by the completion watchdog.
    var playbackRate: Double = 1.0
    /// Wall-clock estimate of when the queued audio finishes, updated on every scheduled buffer.
    private var estimatedPlaybackEnd: CFAbsoluteTime = 0

    /// Set while the engine graph is being torn down/rebuilt so our own VP toggling and restarts do not
    /// re-enter through `AVAudioEngineConfigurationChange`.
    private(set) var isReconfiguring = false
    private var ignoreConfigChangesUntil: CFAbsoluteTime = 0
    private var restartDebounce: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Engine restarts completed since launch (log `[audio] restart count=<n>`).
    private(set) var restartCount = 0
    /// The session/engine went down and has not been restarted yet.
    private(set) var needsRestart = false

    /// The engine/session went down (interruption, route change, config change). Called immediately, before
    /// the restart, after playback was stopped.
    var onEngineInterrupted: ((String) -> Void)?
    /// The engine was restarted (or failed to). Called on the MainActor.
    var onEngineRestarted: ((Bool) -> Void)?

    /// Thread-safe bridge between MainActor and the real-time audio thread.
    let bridge = AudioBridge()

    let ttsFormat: AVAudioFormat

    static let debounceMs = 150
    static let postRestartQuietSeconds = 0.4

    init() {
        ttsFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24000, // PocketTTS sample rate
            channels: 1,
            interleaved: false
        )!
    }

    /// Whether TTS is currently playing.
    var isSpeaking: Bool { bridge.isSpeaking }
    var engineIsRunning: Bool { engine?.isRunning ?? false }
    var isInputCaptureActive: Bool { inputCaptureActive }
    var isInputTapInstalled: Bool { inputTapInstalled }
    var queuedBufferCount: Int { queuedBuffers }

    // MARK: - Permissions

    /// Explicit microphone permission request at start (iOS 17 `AVAudioApplication`).
    @discardableResult
    func requestMicPermission() async -> MicPermission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: micPermission = .granted
        case .denied: micPermission = .denied
        default:
            let granted = await AVAudioApplication.requestRecordPermission()
            micPermission = granted ? .granted : .denied
        }
        logger.info("[audio] mic permission=\(micPermission.rawValue)")
        return micPermission
    }

    // MARK: - Lifecycle

    /// Start the audio engine for TTS playback. Call once during app init.
    func start() {
        guard engine == nil else { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker])
            try session.setActive(true)

            let eng = AVAudioEngine()

            // Set up player node for TTS output
            let player = AVAudioPlayerNode()
            eng.attach(player)
            eng.connect(player, to: eng.mainMixerNode, format: ttsFormat)

            self.engine = eng
            self.playerNode = player

            installObserversIfNeeded()
            guard restartEngine(reason: "start", countsAsRestart: false) else {
                throw AudioEngineError.startFailed
            }
            logger.info("[audio] SharedAudioEngine started (TTS ready)")
        } catch {
            self.error = "Audio engine start failed: \(error.localizedDescription)"
            logger.error("[audio] SharedAudioEngine start failed: \(error.localizedDescription)")
        }
    }

    func stop() {
        endInputCapture()
        restartDebounce?.cancel()
        restartDebounce = nil
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        isRunning = false
        aecActive = false
        queuedBuffers = 0
        playbackEpoch += 1
        bridge.isSpeaking = false
        bridge.inputContinuation = nil
        logger.info("[audio] SharedAudioEngine stopped")
    }

    // MARK: - Engine (re)start

    /// The single place that tears down and rebuilds the graph: stops the engine, (re)applies voice processing,
    /// reconnects the player, re-installs the input tap (idempotently) if capture is wanted, starts the engine and,
    /// only if it is running, starts the player node. Returns whether the engine is running afterwards.
    @discardableResult
    func restartEngine(reason: String, countsAsRestart: Bool = true) -> Bool {
        guard let eng = engine, let player = playerNode else { return false }
        isReconfiguring = true
        defer {
            isReconfiguring = false
            ignoreConfigChangesUntil = CFAbsoluteTimeGetCurrent() + Self.postRestartQuietSeconds
        }

        player.stop()
        eng.stop()
        removeInputTap(eng)

        if inputCaptureActive {
            // Enable VP on both input and output for hardware AEC. Must be set while the engine is stopped.
            do {
                try eng.inputNode.setVoiceProcessingEnabled(true)
                try eng.outputNode.setVoiceProcessingEnabled(true)
                vpEnabled = eng.inputNode.isVoiceProcessingEnabled && eng.outputNode.isVoiceProcessingEnabled
                logger.info("[audio] voice processing AEC enabled=\(vpEnabled)")
            } catch {
                logger.warning("[audio] voice processing not available: \(error.localizedDescription)")
            }
        }
        // VP toggling can reset the graph: always reconnect while stopped.
        eng.connect(player, to: eng.mainMixerNode, format: ttsFormat)
        if inputCaptureActive { installInputTap(eng) }

        eng.prepare()
        do {
            try eng.start()
        } catch {
            logger.error("[audio] engine start failed reason=\(reason): \(error.localizedDescription)")
            self.error = "Audio engine start failed: \(error.localizedDescription)"
        }
        let running = eng.isRunning
        if running { ensurePlayerPlaying() }
        isRunning = running
        aecActive = running && vpEnabled
        needsRestart = !running
        if countsAsRestart { restartCount += 1 }
        let rate = running && inputCaptureActive ? eng.inputNode.outputFormat(forBus: 0).sampleRate : 0
        logger.info("[audio] restart count=\(restartCount) reason=\(reason) running=\(running) aecActive=\(aecActive) inputRate=\(Int(rate)) ioBufferMs=\(String(format: "%.1f", AVAudioSession.sharedInstance().ioBufferDuration * 1000))")
        return running
    }

    private func installInputTap(_ eng: AVAudioEngine) {
        // Idempotent: never stack a second tap on bus 0 (installTap raises an NSException if one exists).
        eng.inputNode.removeTap(onBus: 0)
        let audioBridge = self.bridge
        // format: nil lets VP choose the correct format; the engine is stopped so the graph can change.
        eng.inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            if let ch0 = buffer.floatChannelData?[0] {
                audioBridge.inputRMS = AudioBridge.rms(ch0, count: Int(buffer.frameLength))
            }
            audioBridge.inputTapCount &+= 1

            // Copy buffer: the original may be reused by the audio engine
            guard let copy = AVAudioPCMBuffer(
                pcmFormat: buffer.format,
                frameCapacity: buffer.frameLength
            ) else { return }
            copy.frameLength = buffer.frameLength
            if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
                for ch in 0..<Int(buffer.format.channelCount) {
                    dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
                }
            }

            if !audioBridge.micMuted {
                audioBridge.yieldInput(copy)
            }
        }
        inputTapInstalled = true
    }

    private func removeInputTap(_ eng: AVAudioEngine) {
        eng.inputNode.removeTap(onBus: 0)
        inputTapInstalled = false
    }

    /// The only caller of `AVAudioPlayerNode.play()`. Never plays a node whose engine is not running.
    private func ensurePlayerPlaying() {
        guard let eng = engine, eng.isRunning, let node = playerNode, !node.isPlaying else { return }
        node.play()
    }

    // MARK: - Interruption / route / config change recovery

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self, let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                let resume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
                self.handleInterruption(type: type, shouldResume: resume)
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                self.handleRouteChange(reason: reason)
            }
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        })
    }

    func handleInterruption(type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            logger.info("[audio] interruption began")
            engineWentDown(reason: "interruption")
            needsRestart = true
        case .ended:
            restartDebounce?.cancel()
            restartDebounce = nil
            guard shouldResume else {
                // Stay down; the next toggle (or foreground) recovers through `recoverEngine`, which reactivates
                // the session first.
                needsRestart = true
                logger.info("[audio] interruption ended restarted=false shouldResume=false")
                return
            }
            let ok = recoverEngine(reason: "interruption-ended")
            logger.info("[audio] interruption ended restarted=\(ok)")
            onEngineRestarted?(ok)
            if !ok { scheduleRetry(attempt: 1) }
        @unknown default:
            break
        }
    }

    func handleRouteChange(reason: AVAudioSession.RouteChangeReason) {
        // Only a real device change matters. `.routeConfigurationChange` / `.categoryChange` are posted by our own
        // VP toggling right after `begin-capture` (verified on device: it re-entered a second restart), and
        // wake-from-sleep is irrelevant.
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override:
            logger.info("[audio] route change reason=\(reason.rawValue)")
            engineWentDown(reason: "route-change")
            scheduleRestart(reason: "route-change")
        default:
            break
        }
    }

    func handleConfigurationChange() {
        let now = CFAbsoluteTimeGetCurrent()
        guard !isReconfiguring, now >= ignoreConfigChangesUntil else {
            // Probably self-induced, but a real change inside the quiet window must not be lost: re-check once
            // the window expires and restart only if the engine is actually down.
            logger.debug("[audio] config change inside quiet window; deferred check")
            let wait = max(ignoreConfigChangesUntil - now, 0) + 0.05
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !self.isReconfiguring, self.engine != nil, !self.engineIsRunning,
                      self.restartDebounce == nil else { return }
                logger.info("[audio] deferred config check: engine down, restarting")
                self.engineWentDown(reason: "config-change-deferred")
                self.scheduleRestart(reason: "config-change-deferred")
            }
            return
        }
        logger.info("[audio] engine configuration change")
        engineWentDown(reason: "config-change")
        scheduleRestart(reason: "config-change")
    }

    /// Stops playback (epoch++) and tells the pipeline to drop its turn.
    private func engineWentDown(reason: String) {
        stopPlayback()
        onEngineInterrupted?(reason)
    }

    /// Coalesces bursts of route/config notifications into exactly one restart.
    private func scheduleRestart(reason: String) {
        restartDebounce?.cancel()
        restartDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.debounceMs))
            guard !Task.isCancelled, let self else { return }
            self.restartDebounce = nil
            let ok = self.recoverEngine(reason: reason)
            self.onEngineRestarted?(ok)
            if !ok { self.scheduleRetry(attempt: 1) }
        }
    }

    /// Recovery entry point for every path that follows an interruption: reactivates the audio session first
    /// (it is usually inactive after a call), then rebuilds the graph once.
    @discardableResult
    func recoverEngine(reason: String) -> Bool {
        if debugFailRecoveries > 0 {
            debugFailRecoveries -= 1
            logger.warning("[audio] debug: forced recovery failure reason=\(reason)")
            needsRestart = true
            return false
        }
        do { try AVAudioSession.sharedInstance().setActive(true) } catch {
            logger.warning("[audio] session reactivation failed reason=\(reason): \(error.localizedDescription)")
            needsRestart = true
            return false
        }
        return restartEngine(reason: reason)
    }

    static let maxRetries = 3

    /// Bounded retry with backoff (0.5 s, 1 s, 2 s) after a failed recovery. The pipeline stays `.interrupted`
    /// until one succeeds; after the last attempt only a manual toggle retries.
    private func scheduleRetry(attempt: Int) {
        guard attempt <= Self.maxRetries else {
            logger.error("[audio] recovery gave up after \(Self.maxRetries) retries")
            return
        }
        restartDebounce?.cancel()
        let delay = 0.5 * pow(2.0, Double(attempt - 1))
        restartDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.restartDebounce = nil
            let ok = self.recoverEngine(reason: "retry-\(attempt)")
            logger.info("[audio] retry \(attempt) ok=\(ok)")
            if ok { self.onEngineRestarted?(true) } else { self.scheduleRetry(attempt: attempt + 1) }
        }
    }

    // MARK: - STT (Input Capture)

    /// Start capturing mic input with Voice Processing AEC.
    /// Rebuilds the graph once so the tap is installed with a valid (VP) format.
    func beginInputCapture() {
        guard engine != nil, !inputCaptureActive else { return }
        if micPermission == .denied {
            error = "Microphone access denied"
            logger.error("[audio] input capture refused: mic permission denied")
            return
        }
        inputCaptureActive = true
        if restartEngine(reason: "begin-capture", countsAsRestart: true) {
            logger.info("[audio] input capture started aecActive=\(aecActive)")
        } else {
            inputCaptureActive = false
            self.error = "Mic capture failed: engine did not start"
            logger.error("[audio] input capture failed: engine not running")
        }
    }

    /// Stop capturing mic input. Engine keeps running for TTS.
    func endInputCapture() {
        guard let eng = engine, inputCaptureActive else { return }
        removeInputTap(eng)
        inputCaptureActive = false
        bridge.inputContinuation = nil
        logger.info("[audio] input capture stopped")
    }

    // MARK: - TTS (Playback)

    /// Schedule a TTS audio buffer for playback.
    func scheduleTTSBuffer(_ samples: [Float]) {
        guard !samples.isEmpty, let node = playerNode else { return }
        if !(engine?.isRunning ?? false) {
            // The engine went down (interruption without resume): bring it back before scheduling.
            guard restartEngine(reason: "schedule-while-down") else { return }
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channelData = buffer.floatChannelData {
            samples.withUnsafeBufferPointer { src in
                channelData[0].update(from: src.baseAddress!, count: samples.count)
            }
        }

        let epoch = playbackEpoch
        queuedBuffers += 1
        bridge.isSpeaking = true
        samples.withUnsafeBufferPointer { bridge.outputRMS = AudioBridge.rms($0.baseAddress!, count: samples.count) }
        bridge.outputBuffersScheduled += 1

        // Watchdog estimate, re-evaluated on every buffer: end of queued audio at the current rate.
        let now = CFAbsoluteTimeGetCurrent()
        let duration = Self.playbackDuration(frames: samples.count, sampleRate: ttsFormat.sampleRate, rate: playbackRate)
        estimatedPlaybackEnd = max(estimatedPlaybackEnd, now) + duration

        ensurePlayerPlaying()
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackEpoch == epoch else { return }
                self.queuedBuffers = max(self.queuedBuffers - 1, 0)
                if self.queuedBuffers == 0 {
                    self.bridge.isSpeaking = false
                }
            }
        }
    }

    /// Stop all TTS playback immediately. Never calls `play()` (that raises an NSException on a stopped
    /// engine); the next `scheduleTTSBuffer` / `restartEngine` restarts the node.
    func stopPlayback() {
        playerNode?.stop()
        playerNode?.reset()
        playbackEpoch += 1
        queuedBuffers = 0
        estimatedPlaybackEnd = 0
        bridge.isSpeaking = false
    }

    /// Wait for all queued TTS buffers (of the current epoch) to finish playing. `.dataPlayedBack` is the
    /// primary signal; the deadline is only a watchdog (`queued audio / rate + 1 s`, extended by every buffer).
    func waitForPlaybackCompletion() async {
        let epoch = playbackEpoch
        while queuedBuffers > 0, playbackEpoch == epoch {
            try? await Task.sleep(for: .milliseconds(20))
            if Task.isCancelled { break }
            if CFAbsoluteTimeGetCurrent() > estimatedPlaybackEnd + 1.0, queuedBuffers > 0, playbackEpoch == epoch {
                logger.warning("[audio] playback watchdog fired queued=\(queuedBuffers)")
                stopPlayback()   // bumps the epoch so late completions of dropped buffers are ignored
                break
            }
        }
    }

    /// Wall-clock seconds `frames` take to play at `rate` (time-pitch).
    nonisolated static func playbackDuration(frames: Int, sampleRate: Double, rate: Double) -> Double {
        Double(frames) / sampleRate / max(rate, 0.1)
    }

    // MARK: - Test hooks

    /// Harness: the next N `recoverEngine` calls fail without touching the engine.
    var debugFailRecoveries = 0

    /// Stops the engine without any bookkeeping, as the OS does on an interruption (harness/tests).
    func debugStopEngineAbruptly() {
        playerNode?.pause()
        engine?.stop()
        isRunning = false
    }
}

enum AudioEngineError: LocalizedError {
    case startFailed
    var errorDescription: String? { "Audio engine failed to start" }
}
