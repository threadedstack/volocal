import Foundation
import Combine
import os

private let logger = VLog.logger("pipeline")

/// Orchestrates the full voice pipeline: STT -> LLM -> TTS
/// Listens for completed utterances from STT, generates LLM responses,
/// buffers into sentences, and sends to TTS for playback.
/// Supports barge-in: user can speak while AI is talking to interrupt.
@MainActor
final class VoicePipeline: ObservableObject {
    @Published private(set) var state: PipelineState = .idle
    @Published var conversationHistory: [ConversationMessage] = []
    @Published var currentTranscript: String = ""
    @Published var currentResponse: String = ""
    @Published var loadingStatus: String?
    @Published var isReady: Bool = false
    @Published var partialTranscript: String = ""
    @Published var currentError: String?

    let sttManager = STTManager()
    let llmManager = LLMManager()
    let ttsManager = TTSManager()
    let sharedAudio = SharedAudioEngine()
    private let sentenceBuffer = SentenceBuffer()

    private var generationTask: Task<Void, Never>?
    private var sentenceQueue: [String] = []
    private var speakingTask: Task<Void, Never>?
    /// Turn bookkeeping (revision, pending segments, completion). Every mutation re-publishes `state`.
    private var tracker = TurnTracker() {
        didSet { if state != tracker.phase { state = tracker.phase } }
    }
    private var turnRevision: Int { tracker.revision }
    private var cancellables = Set<AnyCancellable>()

    /// Maximum conversation history entries (system prompt excluded).
    /// Each exchange is 2 entries (user + assistant). Keep last ~4 exchanges.
    private let maxHistoryEntries = 8

    init() {
        setupCallbacks()
        // Forward partial transcript from STT manager
        sttManager.$partialResult
            .receive(on: DispatchQueue.main)
            .assign(to: &$partialTranscript)
    }

    var metrics: SystemMetrics?

    func configure(llmModelPath: String?) async {
        MemoryBudget.bootSampler.start()
        defer {
            MemoryBudget.bootSampler.stop()
            MemoryBudget.bootCeilingBytes = MemoryBudget.ceiling()
            let pass = MemoryBudget.bootPeakPasses(peak: MemoryBudget.bootSampler.peak, ceiling: MemoryBudget.bootCeilingBytes)
            logger.info("[mem] boot_peak_gate=\(pass ? "PASS" : "FAIL") limit=\(MemoryBudget.bootPeakLimitFraction) no_llm_ceiling_mb=\(MemoryBudget.mb(MemoryBudget.noLLMCeilingBytes)) llm_model_mb=\(MemoryBudget.mb(MemoryBudget.llmModelBytes))")
            logger.info("[mem] ceiling=\(MemoryBudget.mb(MemoryBudget.bootCeilingBytes)) entitled=\(MemoryBudget.entitled) boot_peak_mb=\(MemoryBudget.mb(MemoryBudget.bootSampler.peak)) footprint_mb=\(MemoryBudget.mb(MemoryBudget.footprint())) available_mb=\(MemoryBudget.mb(MemoryBudget.available()))")
        }
        // Start shared audio engine (mic permission is requested explicitly first)
        await sharedAudio.requestMicPermission()
        sharedAudio.start()

        // Inject shared audio into managers
        sttManager.sharedAudio = sharedAudio
        ttsManager.sharedAudio = sharedAudio

        loadingStatus = "Loading speech recognition..."
        metrics?.beginTracking("STT (Parakeet EOU)")
        await MemoryBudget.measure("stt") { await sttManager.initialize() }
        metrics?.endTracking("STT (Parakeet EOU)")
        MemoryBudget.noLLMCeilingBytes = MemoryBudget.ceiling()

        loadingStatus = "Loading language model..."
        if let path = llmModelPath {
            metrics?.beginTracking("LLM (llama.cpp)")
            do {
                try await MemoryBudget.measure("llm") { try await llmManager.loadModel(path: path) }
                MemoryBudget.llmModelBytes = llmManager.modelSizeBytes
            } catch {
                logger.error("LLM load failed: \(error.localizedDescription)")
                currentError = "LLM failed to load: \(error.localizedDescription)"
                loadingStatus = nil
                // Don't set isReady — stay on loading screen with error
                return
            }
            metrics?.endTracking("LLM (llama.cpp)")
        }

        loadingStatus = "Loading text-to-speech..."
        ttsManager.metrics = metrics
        await MemoryBudget.measure("tts") { await ttsManager.initialize() }

        loadingStatus = nil
        isReady = true
    }

    func toggleListening() {
        switch state {
        case .idle:
            startListening()
        case .listening:
            stopListening()
        case .processing, .speaking:
            interrupt()
        case .interrupted:
            // Audio session did not resume on its own: try to bring the engine back.
            let ok = sharedAudio.recoverEngine(reason: "toggle-while-interrupted")
            if ok {
                tracker.audioRecovered(listening: sttManager.isListening)
                currentError = nil
            } else {
                currentError = "Audio engine could not restart. Tap again to retry."
            }
            logger.info("[audio] manual recovery ok=\(ok)")
        }
    }

    func resetChat() {
        if state == .processing || state == .speaking {
            interrupt()
        }
        if state == .listening {
            stopListening()
        }
        conversationHistory.removeAll()
        currentTranscript = ""
        currentResponse = ""
        currentError = nil
    }

    #if DEBUG
    /// Harness hook: run a full turn from injected text, bypassing STT.
    func debugInjectUtterance(_ text: String) {
        if state == .idle { tracker.startListening() }
        handleUtterance(text)
    }
    #endif

    // MARK: - Pipeline Control

    private func startListening() {
        tracker.startListening()
        currentTranscript = ""
        currentError = nil
        sttManager.startListening()
    }

    private func stopListening() {
        sttManager.stopListening()
        cancelTurnWork()
        tracker.stopListening()
    }

    /// Cancels everything a turn owns (LLM, TTS, queue). Does not touch the tracker.
    private func cancelTurnWork() {
        ttsManager.stop()
        llmManager.stopGeneration()
        generationTask?.cancel()
        generationTask = nil
        speakingTask?.cancel()
        speakingTask = nil
        sentenceQueue.removeAll()
        sentenceBuffer.reset()
        currentResponse = ""
    }

    private func interrupt() {
        let was = tracker.interrupt()
        cancelTurnWork()
        if was { logger.info("[turn] end reason=interrupted rev=\(tracker.revision)") }
        // Don't stop STT: mic stays open for barge-in. The ASR is NOT reset here: the interrupting words
        // must reach their own EOU; the ASR loop resets itself right after that EOU.
        sttManager.resetForNextUtterance()
    }

    // MARK: - Callbacks

    private func setupCallbacks() {
        // A01 (R2): the LLM has already aborted and waited for the in-flight decode; reset the turn.
        llmManager.onInterrupted = { [weak self] in
            guard let self, self.tracker.isTurnActive else { return }
            self.interrupt()
        }
        sttManager.onUtteranceCompleted = { [weak self] text in
            Task { @MainActor in
                self?.handleUtterance(text)
            }
        }

        sttManager.onSpeechDetected = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Barge-in: user started speaking while AI is active. Without hardware AEC the assistant's own
                // voice would trigger this, so only an explicit toggle interrupts then.
                guard self.tracker.isTurnActive else { return }
                guard self.sharedAudio.aecActive else {
                    logger.warning("[barge] ignored: aecActive=false (toggle to interrupt)")
                    return
                }
                self.interrupt()
            }
        }

        sharedAudio.onEngineInterrupted = { [weak self] reason in
            guard let self else { return }
            let hadTurn = self.tracker.audioInterrupted()
            self.cancelTurnWork()
            self.sttManager.resetForNextUtterance()
            self.sttManager.requestASRReset()
            logger.info("[turn] end reason=interrupted audio=\(reason) hadTurn=\(hadTurn)")
        }
        sharedAudio.onEngineRestarted = { [weak self] ok in
            guard let self else { return }
            if ok {
                self.tracker.audioRecovered(listening: self.sttManager.isListening)
                self.currentError = nil
            } else {
                self.currentError = "Audio engine could not restart. Tap to retry."
            }
            logger.info("[audio] pipeline recovered ok=\(ok) state=\(String(describing: self.state))")
        }
    }

    private func handleUtterance(_ text: String) {
        // If AI is still active, interrupt first
        if tracker.isTurnActive {
            interrupt()
        }
        guard tracker.phase == .listening else { return }

        // An interrupted turn leaves its user message dangling: merge instead of stacking user messages.
        conversationHistory.appendUserMessage(text)
        currentTranscript = text

        // Forward partial transcript
        partialTranscript = sttManager.partialResult

        // The ASR is reset by its own processing task right after the EOU (not here).
        sttManager.resetForNextUtterance()

        let myRevision = tracker.beginTurn()
        currentResponse = ""
        sentenceBuffer.reset()
        sentenceQueue.removeAll()
        logger.info("[turn] begin rev=\(myRevision)")

        // Synchronous: the buffer calls back on this actor, inside `append`/`flush`, so no sentence can be
        // queued for a turn that was interrupted in between.
        sentenceBuffer.onSentenceReady = { [weak self] sentence in
            MainActor.assumeIsolated { self?.handleSentence(sentence, revision: myRevision) }
        }

        generationTask = Task {
            // History already includes the user message we just appended.
            // generate() should NOT re-append the prompt.
            for await token in llmManager.generate(history: conversationHistory) {
                guard !Task.isCancelled, myRevision == turnRevision else { break }
                currentResponse += token
                sentenceBuffer.append(token)
            }

            guard !Task.isCancelled, myRevision == turnRevision else { return }

            sentenceBuffer.flush()

            // Only append non-empty assistant messages
            if !currentResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let assistantMessage = ConversationMessage(role: .assistant, text: currentResponse)
                conversationHistory.append(assistantMessage)
                trimHistory()
            }
            // Clear so the partial response bubble disappears
            // (the response is now in conversationHistory)
            currentResponse = ""

            // The queue was counted synchronously during append/flush, so completion is decided here or
            // in the last segment's completion, whichever comes last.
            if tracker.generationEnded(revision: myRevision) != nil {
                logger.info("[turn] end reason=complete rev=\(myRevision)")
            }
        }
    }

    private func handleSentence(_ sentence: String, revision: Int) {
        guard tracker.segmentQueued(revision: revision) else { return } // stale turn
        sentenceQueue.append(sentence)
        processNextSentence(revision: revision)
    }

    private func processNextSentence(revision myRevision: Int) {
        guard myRevision == turnRevision, speakingTask == nil, !sentenceQueue.isEmpty else { return }

        let sentence = sentenceQueue.removeFirst()
        guard tracker.segmentStarted(revision: myRevision) else { return }
        speakingTask = Task {
            await ttsManager.speak(sentence)
            guard !Task.isCancelled, myRevision == turnRevision else { return }
            speakingTask = nil
            if tracker.segmentFinished(revision: myRevision) != nil {
                logger.info("[turn] end reason=complete rev=\(myRevision)")
                return
            }
            processNextSentence(revision: myRevision)
        }
    }

    /// Trim conversation history to prevent context overflow.
    /// Keeps the most recent exchanges within maxHistoryEntries.
    private func trimHistory() {
        while conversationHistory.count > maxHistoryEntries {
            conversationHistory.removeFirst()
            // Remove in pairs if possible to keep user/assistant aligned
            if !conversationHistory.isEmpty && conversationHistory.first?.role == .assistant {
                conversationHistory.removeFirst()
            }
        }
    }
}
