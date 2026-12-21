import Foundation
import AVFoundation
import FluidAudio
import os

private let logger = VLog.logger("stt")

/// Wraps FluidAudio's StreamingEouAsrManager for real-time speech-to-text
/// with native end-of-utterance detection on Apple Neural Engine.
/// Uses SharedAudioEngine for mic input instead of creating its own AVAudioEngine.
@MainActor
final class STTManager: ObservableObject {
    @Published var transcript: String = ""
    @Published var isListening: Bool = false
    @Published var partialResult: String = ""
    @Published var error: String?

    /// Called when a complete utterance is detected (EOU)
    var onUtteranceCompleted: ((String) -> Void)?

    /// Barge-in hook (R3-15): called when the partial transcript meets the word criterion (>= 3 words, or 2 held
    /// for 150 ms). Returns whether the speech was accepted; a rejection (gate) keeps the latch open so the next
    /// partial is evaluated again.
    var onSpeechDetected: (() -> Bool)?

    /// Called once per utterance at its first non-empty partial (pre-warm, echo context). Not a barge-in hook.
    var onFirstPartial: (() -> Void)?

    /// Word criterion for `onSpeechDetected`; its config follows the audio settings.
    var wordCriterion = SpeechWordCriterion()
    private var hasSeenFirstPartial = false

    /// Shared audio engine — injected by VoicePipeline
    weak var sharedAudio: SharedAudioEngine?

    private var asrManager: StreamingEouAsrManager?
    /// End-of-utterance silence (ms) before an utterance is final (S05). `StreamingEouAsrManager.eouDebounceMs` is a
    /// public var the streaming loop re-reads on every chunk, so a change applies live (`setEouDebounce`).
    /// Whether silence may end the turn right now (see `SilenceArmingRule`); the pipeline feeds it.
    let silenceArming = SilenceArming()
    private(set) var eouDebounceMs = VoiceSettings().eouDebounceMs
    /// Utterances finalized by an end-of-utterance since launch (harness `state.voice.eouCount`).
    private(set) var eouCount = 0
    private var hasFiredSpeechDetected = false
    private var isStopping = false

    /// Serial stream for backpressure — prevents unbounded Task spawning per audio buffer.
    /// Lossy (`.bufferingNewest(8)`): control markers never travel in it, see `ASRResetControl`.
    private var bufferContinuation: AsyncStream<PooledAudio>.Continuation?
    private var processingTask: Task<Void, Never>?
    /// EOU/reset flags owned by the processing task (R3-11): the reset is applied by the task itself right
    /// after the EOU, before the next buffer, never by a free-floating MainActor `Task`.
    private let resetControl = ASRResetControl()

    /// X04: energy-VAD gate control (shared flag from the ThermalGovernor) and the duty-cycle statistics.
    let vad = VADGateControl(flag: ThermalGovernor.shared.vadGateFlag, aecFlag: ThermalGovernor.shared.aecActiveFlag)

    init() {}

    /// Download Parakeet EOU models from HuggingFace and load into memory.
    func initialize() async {
        do {
            let modelsDir = Self.modelsDirectory()
            let modelDir = modelsDir.appendingPathComponent(Repo.parakeetEou320.folderName)

            let encoderPath = modelDir.appendingPathComponent("streaming_encoder.mlmodelc")
            if !FileManager.default.fileExists(atPath: encoderPath.path) {
                logger.info("Downloading Parakeet EOU models...")
                try await DownloadUtils.downloadRepo(.parakeetEou320, to: modelsDir)
                logger.info("Parakeet EOU models downloaded")
            }

            let manager = StreamingEouAsrManager(chunkSize: .ms320, eouDebounceMs: eouDebounceMs)

            await manager.setPartialCallback { [weak self] text in
                Task { @MainActor in
                    guard let self, !self.isStopping else { return }
                    self.partialResult = text
                    self.handlePartial(text, now: CFAbsoluteTimeGetCurrent())
                }
            }

            let arming = self.silenceArming
            await manager.setSilenceArming { arming.isArmed() }

            let control = self.resetControl
            await manager.setEouCallback { [weak self] text in
                // Inside `process`: flag the reset now so the loop resets before the next buffer.
                control.noteEOU()
                Task { @MainActor in
                    guard let self, !self.isStopping else { return }
                    let finalText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !finalText.isEmpty else { return }
                    self.eouCount += 1
                    logger.info("[stt] eou text=\(finalText)")
                    self.transcript = finalText
                    self.partialResult = ""
                    self.hasFiredSpeechDetected = false
                    self.hasSeenFirstPartial = false
                    self.wordCriterion.reset()
                    self.onUtteranceCompleted?(finalText)
                }
            }

            logger.info("Loading Parakeet EOU models from \(modelDir.path)...")
            try await manager.loadModels(modelDir: modelDir)
            self.asrManager = manager
            logger.info("[stt] eou debounce=\(eouDebounceMs)ms")
            logger.info("Parakeet EOU ready")
        } catch {
            self.error = "STT init failed: \(error.localizedDescription)"
            logger.error("STT init failed: \(error.localizedDescription)")
        }
    }

    /// Sets the end-of-utterance silence live (clamped to the settings range). Before the ASR is loaded it only
    /// records the value, which the manager is then created with.
    func setEouDebounce(_ ms: Int) async {
        let v = min(max(ms, VoiceSettings.eouRange.lowerBound), VoiceSettings.eouRange.upperBound)
        eouDebounceMs = v
        await asrManager?.applyEouDebounce(v)
        logger.info("[stt] eou debounce=\(v)ms")
    }

    /// One partial transcript: first-partial callback once per utterance, then the barge-in word criterion.
    func handlePartial(_ text: String, now: Double) {
        let words = text.split(separator: " ").count
        if !hasSeenFirstPartial, words >= 1 {
            hasSeenFirstPartial = true
            onFirstPartial?()
        }
        guard !hasFiredSpeechDetected else { return }
        if wordCriterion.update(words: words, now: now) {
            if onSpeechDetected?() ?? true { hasFiredSpeechDetected = true }
        }
    }

    /// Returns true only when the mic is capturing into the ASR loop (or already was). A false return means the
    /// caller must NOT report `.listening`: the pipeline would claim to hear while nothing reaches the ASR.
    @discardableResult
    func startListening() -> Bool {
        if isListening { return true }
        guard asrManager != nil else {
            error = "STT not initialized"
            return false
        }
        guard let sharedAudio else {
            error = "No shared audio engine"
            return false
        }

        isStopping = false

        // Set up serial AsyncStream for backpressure
        let (stream, continuation) = AsyncStream.makeStream(
            of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8)
        )
        self.bufferContinuation = continuation

        let adapter = EouAsrAdapter(manager: asrManager!)
        let control = resetControl
        let vadControl = vad
        processingTask = Task { [weak self] in
            await ASRLoop.run(
                stream: stream, asr: adapter, control: control,
                onReset: { lag in logger.info("[stt] reset applied lag_ms=\(String(format: "%.1f", lag))") },
                onError: { err in
                    Task { @MainActor in self?.error = "STT error: \(err.localizedDescription)" }
                },
                vad: vadControl
            )
        }

        // Start mic capture with VP AEC (restarts engine with tap installed).
        // Set bridge continuation so tap handler delivers buffers to our stream.
        sharedAudio.bridge.inputContinuation = continuation
        silenceArming.attach(sharedAudio.bridge)
        sharedAudio.beginInputCapture()

        isListening = true
        transcript = ""
        partialResult = ""
        hasFiredSpeechDetected = false
        hasSeenFirstPartial = false
        wordCriterion.reset()
        error = nil
        logger.info("STT listening started")
        return true
    }

    func stopListening() {
        isStopping = true

        // Stop mic capture and disconnect from stream
        sharedAudio?.endInputCapture()
        bufferContinuation?.finish()
        bufferContinuation = nil
        processingTask?.cancel()
        processingTask = nil

        isListening = false
        hasSeenFirstPartial = false
        // The next processing loop applies this before its first buffer, so a restart never inherits
        // half an utterance.
        resetControl.requestReset()

        Task {
            _ = try? await asrManager?.finish()
            await asrManager?.reset()
        }

        logger.info("STT listening stopped")
    }

    /// Clears the per-utterance UI/latch state without touching the ASR. The ASR itself is reset by the
    /// processing task right after each EOU; resetting here would discard the words of a user who is already
    /// speaking (barge-in) and interleave with `process()`.
    func resetForNextUtterance() {
        silenceArming.setUtteranceDuringSpeech(false)
        hasFiredSpeechDetected = false
        wordCriterion.reset()
        partialResult = ""
    }

    /// Asks the processing loop to reset the ASR before the next buffer (audio interruption, restart).
    func requestASRReset() { resetControl.requestReset() }

    /// Simulate a transcript for testing without a real microphone.
    func simulateTranscript(_ text: String) {
        transcript += text + "\n"
        partialResult = ""
        onUtteranceCompleted?(text)
    }

    // MARK: - Private

    static func modelsDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Bridges FluidAudio's actor to the testable `AsrProcessing` loop.
struct EouAsrAdapter: AsrProcessing {
    let manager: StreamingEouAsrManager

    func process(_ buffer: AVAudioPCMBuffer) async throws {
        _ = try await manager.process(audioBuffer: buffer)
    }

    func reset() async {
        await manager.reset()
    }
}

extension StreamingEouAsrManager {
    /// Actor-isolated setter for the public `eouDebounceMs` (an actor's properties cannot be assigned from outside).
    func applyEouDebounce(_ ms: Int) { eouDebounceMs = ms }
}

/// Silence endpointing (S05) lives in the vendored ASR manager; the alias makes it testable from the app module.
typealias SilenceEndpointer = UtteranceEndpointer
