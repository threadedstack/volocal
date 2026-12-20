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

    /// Maximum conversation entries kept for the UI/session (system prompt excluded). The prompt itself is
    /// bounded by the provider's `HistoryWindow` (A07, last 6 turns / ~600 tokens, hysteresis), so this cap is
    /// only a memory guard and is large enough not to move the prompt's token prefix every turn.
    private let maxHistoryEntries = 80

    /// A07: what the last turn's event stream contained (harness `state.pipeline`, tests).
    private(set) var reasoningSignals = 0
    private(set) var restartCount = 0
    private(set) var continueCount = 0
    private(set) var routeLog: [String] = []
    @Published private(set) var activeRoute = "local"
    /// True from a `.reasoning` event until the next token (R02 shows a 'remote thinking' chip).
    @Published private(set) var isReasoning = false
    /// M03 hook: clear the ThinkFilter and MoodTagParser (`expectTag: false` for `.continue`, fully re-armed for `.restart`).
    var onParserReset: ((ResetReason) -> Void)?
    /// Called with every sentence queued for speech (tests and the harness assert what is spoken).
    var segmentObserver: ((String) -> Void)?

    init() {
        setupCallbacks()
        // Forward partial transcript from STT manager
        sttManager.$partialResult
            .receive(on: DispatchQueue.main)
            .assign(to: &$partialTranscript)
    }

    var metrics: SystemMetrics?

    func configure(llmModelPath: String?) async {
        MemoryBudget.resetDeltas()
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

        // Decision 5(g): both CoreML components (STT, TTS) load before the LLM, so the no-LLM ceiling
        // is the true STT+TTS ceiling and the LLM's weights never overlap CoreML compilation.
        loadingStatus = "Loading text-to-speech..."
        ttsManager.metrics = metrics
        await MemoryBudget.measure("tts") { await ttsManager.initialize() }
        MemoryBudget.noLLMCeilingBytes = MemoryBudget.ceiling()

        loadingStatus = "Loading language model..."
        if let path = llmModelPath {
            metrics?.beginTracking("LLM (llama.cpp)")
            do {
                try await MemoryBudget.measure("llm") { try await llmManager.loadModel(path: path) }
                MemoryBudget.llmModelBytes = llmManager.modelSizeBytes
                _ = await llmManager.measurePrompt()
            } catch {
                logger.error("LLM load failed: \(error.localizedDescription)")
                currentError = "LLM failed to load: \(error.localizedDescription)"
                loadingStatus = nil
                // Don't set isReady — stay on loading screen with error
                return
            }
            metrics?.endTracking("LLM (llama.cpp)")
        }

        logger.info("[mem] boot_order=\(MemoryBudget.bootOrder.joined(separator: ",")) coreml_first=\(MemoryBudget.coreMLFirst(MemoryBudget.bootOrder))")
        loadingStatus = nil
        isReady = true
    }

    func toggleListening() {
        switch state {
        case .idle:
            guard isReady else {
                logger.info("[stt] listen request ignored: pipeline not ready (STT/TTS/LLM still loading)")
                return
            }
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
        llmManager.local.resetConversationState()
        reasoningSignals = 0; restartCount = 0; continueCount = 0; routeLog = []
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
        currentTranscript = ""
        currentError = nil
        // The tracker enters .listening only when the mic really feeds the ASR (live-mic EOU reliability, G1 #31).
        guard sttManager.startListening() else {
            currentError = sttManager.error ?? "Speech recognition could not start"
            logger.error("[stt] listen start failed: \(currentError ?? "")")
            return
        }
        tracker.startListening()
    }

    private func stopListening() {
        sttManager.stopListening()
        cancelTurnWork()
        tracker.stopListening()
    }

    /// Cancels everything a turn owns (LLM, TTS, queue). Does not touch the tracker.
    private func cancelTurnWork() {
        ttsManager.stop()
        llmManager.cancel()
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
        // G1 #8: backgrounding mid-speech cancelled the TTS; drop the rest of the turn too.
        ttsManager.onInterrupted = { [weak self] in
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
            do {
                for try await event in llmManager.streamResponse(messages: conversationHistory.chatMessages) {
                    guard !Task.isCancelled, myRevision == turnRevision else { break }
                    apply(event, revision: myRevision)
                }
            } catch {
                guard !Task.isCancelled, myRevision == turnRevision else { return }
                logger.error("[llm.gen] stream failed: \(error.localizedDescription)")
                currentError = "The model failed: \(error.localizedDescription)"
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

    /// One backend event (decision 8). Tokens feed the reply and the sentence buffer; `.reasoning` is a signal
    /// only (never spoken, parsed or kept in history); resets follow the restart/continue contract.
    private func apply(_ event: LLMEvent, revision: Int) {
        switch event {
        case .token(let token):
            isReasoning = false
            currentResponse += token
            sentenceBuffer.append(token)
        case .reasoning:
            reasoningSignals += 1
            isReasoning = true
        case .routeChanged(let to):
            activeRoute = to
            routeLog.append(to)
            logger.info("[llm.route] to=\(to)")
        case .reset(.restart):
            // Everything the turn produced so far is void: reply, buffered text and ALL unplayed segments.
            restartCount += 1
            isReasoning = false
            currentResponse = ""
            sentenceBuffer.reset()
            // The segment already handed to TTS is void too: stop it and release its tracker slot.
            var dropped = sentenceQueue.count
            if speakingTask != nil {
                ttsManager.stop()
                speakingTask?.cancel()
                speakingTask = nil
                dropped += 1
            }
            tracker.segmentsDropped(revision: revision, count: dropped)
            sentenceQueue.removeAll()
            onParserReset?(.restart)
            logger.info("[llm.reset] restart rev=\(revision)")
        case .reset(.continue):
            // Same reply, new source: parsers re-arm; sentence buffer, queued segments and mood stay.
            continueCount += 1
            isReasoning = false
            onParserReset?(.continue)
            logger.info("[llm.reset] continue rev=\(revision)")
        }
    }

    private func handleSentence(_ sentence: String, revision: Int) {
        guard tracker.segmentQueued(revision: revision) else { return } // stale turn
        segmentObserver?(sentence)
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
