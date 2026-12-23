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

    /// Words of the utterance in progress that were heard before near-end speech began (the assistant's own echo the
    /// recogniser had already decoded). The barge-in word criterion and the next user turn use only what follows.
    /// Set by the pipeline at the onset, cleared when the utterance ends (`handleUtterance`) or listening starts.
    var echoPrefix = ""

    /// `text` without the leading words it shares with `echoPrefix` (case-insensitive word match).
    nonisolated static func strip(_ text: String, prefix: String) -> String {
        guard !prefix.isEmpty else { return text }
        let p = prefix.split(separator: " "), t = text.split(separator: " ")
        var n = 0
        while n < p.count, n < t.count, p[n].lowercased() == t[n].lowercased() { n += 1 }
        return t[n...].joined(separator: " ")
    }
    /// Near-end speech began: everything decoded so far is echo, and the word criterion starts over with what follows
    /// (a pending retry would otherwise ask the gate about words that are no longer counted).
    func markEchoPrefix() {
        echoPrefix = partialResult
        speechPending = false
        wordCriterion.reset()
    }
    /// The current partial without the echo prefix.
    var partialSinceOnset: String { Self.strip(partialResult, prefix: echoPrefix) }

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
    private var speechPending = false
    private var isStopping = false

    /// Serial stream for backpressure — prevents unbounded Task spawning per audio buffer.
    /// Lossy (`.bufferingNewest(streamCapacity)`): control markers never travel in it, see `ASRResetControl`.
    private var bufferContinuation: AsyncStream<PooledAudio>.Continuation?
    private var processingTask: Task<Void, Never>?
    /// EOU/reset flags owned by the processing task (R3-11): the reset is applied by the task itself right
    /// after the EOU, before the next buffer, never by a free-floating MainActor `Task`.
    private let resetControl = ASRResetControl()

    /// X04: energy-VAD gate control (shared flag from the ThermalGovernor) and the duty-cycle statistics.
    let vad = VADGateControl(flag: ThermalGovernor.shared.vadGateFlag, aecFlag: ThermalGovernor.shared.aecActiveFlag)

    /// Chunks (85 ms each) the audio stream keeps when the ASR lags: ~2.7 s. Barge-in speech must never be the audio
    /// that gets discarded while the LLM and the synthesiser load the phone; 8 (680 ms) was too short for that.
    static let streamCapacity = 32

    init() {}

    /// Load the Parakeet EOU models from the local models directory. Never touches the network (X01): files that
    /// are missing are reported as an error naming them; downloading is the onboarding screen's job.
    func initialize() async {
        do {
            let modelDir = ModelRegistry.sttDirectory
            let missing = ModelRegistry.missingSTTFiles(in: modelDir)
            guard missing.isEmpty else {
                let msg = "Speech recognition models are missing on this device (\(missing.joined(separator: ", "))). Download them from the model screen while online."
                logger.error("[stt] init refused: \(msg)")
                self.error = msg
                return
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
                    // The recognizer can report one end of utterance twice, back to back (seen on the iPhone, 0.1 ms apart): a
                    // second report of the same text inside a person's shortest possible repeat is the same utterance.
                    let now = CFAbsoluteTimeGetCurrent()
                    if finalText == self.lastEouText, now - self.lastEouAt < Self.duplicateEouWindow {
                        logger.info("[stt] eou duplicate ignored text=\(finalText)")
                        return
                    }
                    self.lastEouText = finalText; self.lastEouAt = now
                    self.eouCount += 1
                    logger.info("[stt] eou text=\(finalText)")
                    self.transcript = finalText
                    self.partialResult = ""
                    self.hasFiredSpeechDetected = false
                    self.speechPending = false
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
    private var lastEouText = ""
    private var lastEouAt = 0.0
    static let duplicateEouWindow = 0.5

    func handlePartial(_ text: String, now: Double) {
        if !hasSeenFirstPartial, !text.isEmpty {
            hasSeenFirstPartial = true
            onFirstPartial?()
        }
        guard !hasFiredSpeechDetected else { return }
        let words = Self.strip(text, prefix: echoPrefix).split(separator: " ").count
        speechPending = false
        if wordCriterion.update(words: words, now: now) {
            if onSpeechDetected?() ?? true { hasFiredSpeechDetected = true } else { speechPending = true }
        }
    }

    /// The words are there but the gate said no (grace period, level): ask again without waiting for the next
    /// partial, which on a busy phone can be seconds away.
    func retrySpeechDetected() {
        guard speechPending, !hasFiredSpeechDetected else { return }
        if onSpeechDetected?() ?? true { hasFiredSpeechDetected = true; speechPending = false }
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
            of: PooledAudio.self, bufferingPolicy: .bufferingNewest(Self.streamCapacity)
        )
        self.bufferContinuation = continuation

        let adapter = EouAsrAdapter(manager: asrManager!)
        let control = resetControl
        let vadControl = vad
        processingTask = Task(priority: .userInitiated) { [weak self] in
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
        speechPending = false
        hasSeenFirstPartial = false
        echoPrefix = ""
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
        speechPending = false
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
