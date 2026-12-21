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
        didSet {
            if state != tracker.phase {
                state = tracker.phase
                thermal.faceIdle = (state != .processing && state != .speaking)
            }
        }
    }
    private let thermal = ThermalGovernor.shared
    /// Monotonic ms of the last completed/ended turn (thermal inter-turn cooldown).
    private var lastTurnEndMs: Double?
    /// Revision whose LLM stream is still running (serialized TTS waits for it at `.serious`).
    private var generatingRevision: Int?
    private var turnRevision: Int { tracker.revision }
    private var cancellables = Set<AnyCancellable>()

    /// Maximum conversation entries kept for the UI/session (system prompt excluded). The prompt itself is
    /// bounded by the provider's `HistoryWindow` (A07, last 6 turns / ~600 tokens, hysteresis), so this cap is
    /// only a memory guard and is large enough not to move the prompt's token prefix every turn.
    private let maxHistoryEntries = 80

    // A02b barge-in gate state.
    /// Accepted barge-ins; of which `selfInterrupts` happened while the harness said no user is speaking.
    private(set) var bargeIns = 0
    private(set) var selfInterrupts = 0
    /// Partials rejected by the gate / utterances dropped as echo (R3-10) / the last rejection reason.
    private(set) var gateRejects = 0
    private(set) var echoRejects = 0
    private(set) var tailKept = 0
    private(set) var lastBargeLatencyMs: Double?
    private(set) var lastGateReject = ""
    private(set) var lastGateInput: Float = 0
    private(set) var lastGateOutput: Float = 0
    private(set) var lastGateThreshold: Float = 0
    /// Harness: true while a test plays TTS with a silent/echo-only mic, so any barge-in is a self-interrupt.
    var noUserExpected = false
    private var utteranceContext: UtteranceContext?
    private(set) var firstPartialAt: CFAbsoluteTime = 0
    private var loggedRejects = Set<String>()

    /// A07: what the last turn's event stream contained (harness `state.pipeline`, tests).
    private(set) var reasoningSignals = 0
    private(set) var restartCount = 0
    private(set) var continueCount = 0
    private(set) var routeLog: [String] = []
    @Published private(set) var activeRoute = "local"
    /// M02/M03 wiring: the mood parser strips tags out of the token stream. Every mood event of the turn, in
    /// order, with the segment index it applies to (`[mood] event=happy@3 seg=1`). Cleared per turn.
    private var moodParser = MoodTagParser()
    @Published private(set) var currentMood: (mood: Mood, intensity: Int)?
    private(set) var moodLog: [String] = []
    private(set) var moodEventCount = 0
    /// Canonical raw form of the reply being generated (tags re-rendered as `[mood:x:n]`), kept for the LLM prompt.
    private var rawResponse = ""
    private var segmentsEmitted = 0
    /// What the model actually streamed this turn (before the parser), capped; harness `state.pipeline.lastRawStream`.
    private(set) var lastRawStream = ""
    /// True from a `.reasoning` event until the next token (R02 shows a 'remote thinking' chip).
    @Published private(set) var isReasoning = false
    /// M03 hook: clear the ThinkFilter and MoodTagParser (`expectTag: false` for `.continue`, fully re-armed for `.restart`).
    var onParserReset: ((ResetReason) -> Void)?
    /// Called with every sentence queued for speech (tests and the harness assert what is spoken).
    var segmentObserver: ((String) -> Void)?

    init() {
        thermal.nctxProvider = { [weak self] in self?.llmManager.local.context?.contextSize ?? 0 }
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
        utteranceContext = nil
        currentTranscript = ""
        currentResponse = ""
        currentError = nil
    }

    #if DEBUG
    /// Unit tests: put the published state in a given phase without running a turn.
    func testSetState(_ s: PipelineState) { state = s }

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
        utteranceContext = nil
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
        if was { lastTurnEndMs = FileLogSink.monotonicMs(); logger.info("[turn] end reason=interrupted rev=\(tracker.revision)") }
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

        sttManager.onFirstPartial = { [weak self] in self?.noteFirstPartial() }
        sttManager.onSpeechDetected = { [weak self] in self?.speechDetected() ?? true }
        sttManager.onUtteranceCompleted = { [weak self] text in
            Task { @MainActor in
                self?.handleUtterance(text, fromASR: true)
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

    // MARK: - Barge-in gate (A02b)

    private var gate: BargeGate { BargeGate(config: SettingsStore.shared.audio.bargeConfig) }

    /// First partial of an utterance: remember whether the assistant was (or just had been) speaking.
    private func noteFirstPartial() {
        let now = CFAbsoluteTimeGetCurrent()
        let end = sharedAudio.lastSpeechEndAt
        let since = end > 0 ? (now - end) * 1000 : nil
        let during = EchoGuard.startedDuringSpeech(
            phase: tracker.phase, playbackActive: sharedAudio.isSpeaking, msSincePlaybackEnd: since)
        var ctx = UtteranceContext(startedDuringSpeech: during)
        ctx.tailOnly = during && tracker.phase != .speaking && !sharedAudio.isSpeaking
        utteranceContext = ctx
        firstPartialAt = now
        logger.info("[barge] utterance start during=\(during) tailOnly=\(ctx.tailOnly) msSincePlaybackEnd=\(since.map { String(Int($0)) } ?? "none") phase=\(String(describing: tracker.phase))")
        loggedRejects.removeAll()
        sttManager.wordCriterion.config = SettingsStore.shared.audio.bargeConfig
    }

    /// The partial transcript met the word criterion. Returns whether the STT may latch (accepted or not
    /// applicable); false keeps evaluating on the next partial.
    private func speechDetected() -> Bool {
        let wasActive = tracker.isTurnActive
        guard wasActive || (utteranceContext?.startedDuringSpeech == true && utteranceContext?.gatePassed == false) else { return true }
        let g = gate
        let now = CFAbsoluteTimeGetCurrent()
        let levels = sharedAudio.bridge.levels
        let (inPeak, outPeak) = levels.alignedGateLevels(window: g.config.inputWindowMs / 1000, hold: g.config.outputWindowMs / 1000,
                                                         margin: g.config.margin, floor: g.config.inputFloor, at: now)
        lastGateInput = inPeak; lastGateOutput = outPeak; lastGateThreshold = g.threshold(outputPeak: outPeak)
        var verdict = g.evaluate(aecActive: sharedAudio.aecActive, now: now, lastTTSStart: sharedAudio.lastSpeechStartAt,
                                 lastRestart: sharedAudio.lastRestartAt, inputPeak: inPeak, outputPeak: outPeak)
        if verdict == nil, wasActive, EchoGuard.isOwnWords(sttManager.partialResult, spoken: currentResponse) { verdict = .ownWords }
        if let reason = verdict {
            gateRejects += 1
            lastGateReject = reason.rawValue
            if loggedRejects.insert(reason.rawValue).inserted {
                logger.info("[barge] rejected reason=\(reason.rawValue) input=\(String(format: "%.2f", inPeak)) output=\(String(format: "%.2f", outPeak)) threshold=\(String(format: "%.2f", self.lastGateThreshold)) active=\(wasActive)")
            }
            return false
        }
        utteranceContext?.gatePassed = true
        guard wasActive else { return true }
        bargeIns += 1
        if noUserExpected { selfInterrupts += 1 }
        interrupt()
        let latency = (CFAbsoluteTimeGetCurrent() - (firstPartialAt > 0 ? firstPartialAt : now)) * 1000
        lastBargeLatencyMs = latency
        logger.info("[barge] detected latency_ms=\(Int(latency)) input=\(String(format: "%.2f", inPeak)) output=\(String(format: "%.2f", outPeak)) threshold=\(String(format: "%.2f", self.lastGateThreshold)) self=\(noUserExpected)")
        return true
    }

    /// `fromASR`: a real end-of-utterance. The echo guard (R3-10) may drop it; injected text bypasses it.
    private func handleUtterance(_ text: String, fromASR: Bool = false) {
        if fromASR {
            let ctx = utteranceContext
            utteranceContext = nil
            let g = gate
            let inPeak = sharedAudio.bridge.levels.inputPeak(window: 2.0)
            if let drop = EchoGuard.shouldDrop(ctx, aecActive: sharedAudio.aecActive, inputPeak: inPeak, floor: g.config.inputFloor) {
                echoRejects += 1
                logger.info("[barge] rejected echo text=\(text) reason=\(drop.rawValue) input=\(String(format: "%.2f", inPeak)) aec=\(sharedAudio.aecActive)")
                sttManager.resetForNextUtterance()
                return
            }
            if let ctx, ctx.startedDuringSpeech, !ctx.gatePassed, ctx.tailOnly {
                tailKept += 1
                logger.info("[barge] kept tail turn text=\(text) input=\(String(format: "%.2f", inPeak))")
            }
        }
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
        resetMoodForTurn()
        sentenceBuffer.reset()
        sentenceQueue.removeAll()
        logger.info("[turn] begin rev=\(myRevision)")

        // Synchronous: the buffer calls back on this actor, inside `append`/`flush`, so no sentence can be
        // queued for a turn that was interrupted in between.
        sentenceBuffer.onSentenceReady = { [weak self] sentence in
            MainActor.assumeIsolated { self?.handleSentence(sentence, revision: myRevision) }
        }

        generationTask = Task {
            // X04: inter-turn cooldown (serious/critical) so back-to-back turns do not keep the SoC saturated.
            let wait = thermal.cooldownRemainingMs(sinceTurnEndMs: lastTurnEndMs.map { FileLogSink.monotonicMs() - $0 })
            if wait > 0 {
                logger.info("[thermal] cooldown ms=\(wait) state=\(thermal.level.label)")
                try? await Task.sleep(for: .milliseconds(wait))
                guard !Task.isCancelled, myRevision == turnRevision else { return }
            }
            generatingRevision = myRevision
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

            handle(moodParser.finish())
            generatingRevision = nil
            sentenceBuffer.flush()

            // Only append non-empty assistant messages
            if !currentResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let assistantMessage = ConversationMessage(role: .assistant, text: currentResponse, rawText: rawResponse.isEmpty ? nil : rawResponse)
                conversationHistory.append(assistantMessage)
                trimHistory()
            }
            // Clear so the partial response bubble disappears
            // (the response is now in conversationHistory)
            currentResponse = ""

            // The queue was counted synchronously during append/flush, so completion is decided here or
            // in the last segment's completion, whichever comes last.
            if tracker.generationEnded(revision: myRevision) != nil {
                lastTurnEndMs = FileLogSink.monotonicMs()
                logger.info("[turn] end reason=complete rev=\(myRevision)")
            } else {
                // Serialized mode held the queued sentences back until the reply finished: start speaking now.
                processNextSentence(revision: myRevision)
            }
        }
    }

    /// One backend event (decision 8). Tokens feed the reply and the sentence buffer; `.reasoning` is a signal
    /// only (never spoken, parsed or kept in history); resets follow the restart/continue contract.
    private func apply(_ event: LLMEvent, revision: Int) {
        switch event {
        case .token(let token):
            isReasoning = false
            if lastRawStream.count < 4000 { lastRawStream += token }
            handle(moodParser.feed(token))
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
            rawResponse = ""
            sentenceBuffer.reset()
            moodParser.resetForNewTurn(expectTag: true)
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
            moodParser.resetForNewTurn(expectTag: false)
            onParserReset?(.continue)
            logger.info("[llm.reset] continue rev=\(revision)")
        }
    }

    private func resetMoodForTurn() {
        moodParser.resetForNewTurn(expectTag: true)
        rawResponse = ""
        lastRawStream = ""
        moodLog = []
        segmentsEmitted = 0
    }

    /// Parsed chunks of the reply: text goes to the visible reply and the sentence buffer (never a tag), a mood
    /// is logged and published for the face. The tag applies to the next sentence the buffer emits.
    private func handle(_ chunks: [ParsedChunk]) {
        for chunk in chunks {
            switch chunk {
            case .text(let t):
                currentResponse += t
                rawResponse += t
                sentenceBuffer.append(t)
            case .mood(let m, let n):
                // A tag in the middle of a reply ends the sentence before it, so the mood belongs to what follows.
                if !currentResponse.isEmpty { sentenceBuffer.flush() }
                moodEventCount += 1
                let entry = "\(m.rawValue)@\(n) seg=\(segmentsEmitted)"
                moodLog.append(entry)
                currentMood = (m, n)
                rawResponse += "[mood:\(m.rawValue):\(n)]"
                logger.info("[mood] event=\(entry)")
            }
        }
    }

    private func handleSentence(_ sentence: String, revision: Int) {
        guard tracker.segmentQueued(revision: revision) else { return } // stale turn
        segmentsEmitted += 1
        segmentObserver?(sentence)
        sentenceQueue.append(sentence)
        processNextSentence(revision: revision)
    }

    /// Harness only: the old behaviour (wait for each sentence to finish playing before synthesizing the next).
    var debugSerialTTS = false

    private func processNextSentence(revision myRevision: Int) {
        guard myRevision == turnRevision, speakingTask == nil, !sentenceQueue.isEmpty else { return }
        // X04: at .serious/.critical TTS and LLM never overlap (a sentence waits until the reply is complete).
        if thermal.policy.serializeTTSAndLLM, generatingRevision == myRevision {
            logger.info("[thermal] tts held queued=\(sentenceQueue.count) until llm done")
            return
        }

        let sentence = sentenceQueue.removeFirst()
        guard tracker.segmentStarted(revision: myRevision) else { return }
        speakingTask = Task {
            // Synthesis runs ahead of playback: with more sentences queued, return as soon as this one is
            // generated so the next is synthesized while this one plays (no per-sentence gap; the lead absorbs
            // synthesis that is slower than real time while the LLM decodes). The last one waits for playback.
            await ttsManager.speak(sentence, waitForPlayback: debugSerialTTS)
            guard !Task.isCancelled, myRevision == turnRevision else { return }
            if sentenceQueue.isEmpty {
                await ttsManager.finishPlayback()
                guard !Task.isCancelled, myRevision == turnRevision else { return }
                if !sentenceQueue.isEmpty {   // more arrived while the tail played
                    _ = tracker.segmentFinished(revision: myRevision)
                    speakingTask = nil
                    processNextSentence(revision: myRevision)
                    return
                }
            }
            speakingTask = nil
            if tracker.segmentFinished(revision: myRevision) != nil {
                lastTurnEndMs = FileLogSink.monotonicMs()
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
