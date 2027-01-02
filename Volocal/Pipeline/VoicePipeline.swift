import Foundation
import Combine
import os
import UIKit

private let logger = VLog.logger("pipeline")

/// Orchestrates the full voice pipeline: STT -> LLM -> TTS
/// Listens for completed utterances from STT, generates LLM responses,
/// buffers into sentences, and sends to TTS for playback.
/// Supports barge-in: user can speak while AI is talking to interrupt.
/// Test hook: how many recall blocks were built.
enum RecallPipelineCounters { nonisolated(unsafe) static var blocksBuilt = 0 }

@MainActor
final class VoicePipeline: ObservableObject {
    @Published private(set) var state: PipelineState = .idle
    @Published var conversationHistory: [ConversationMessage] = [] { didSet { historyRevision &+= 1 } }
    /// Counts every change of the history: what the background jobs cache their rendered prompts on (4.5).
    private(set) var historyRevision = 0
    @Published var currentTranscript: String = ""
    @Published var currentResponse: String = ""
    /// Everything the live turn's reply has said (or will say), kept after `currentResponse` is cleared when generation
    /// ends: the speech lasts seconds longer, and the EchoGuard compares what the mic hears with it (A02b).
    private var turnReply = TurnReply()
    @Published var loadingStatus: String?
    @Published var isReady: Bool = false
    @Published var partialTranscript: String = ""
    @Published var currentError: String?

    let sttManager = STTManager()
    let llmManager = LLMManager()
    let ttsManager = TTSManager()
    let sharedAudio = SharedAudioEngine()
    private let sentenceBuffer = SentenceBuffer()

    /// The speech output (`ttsManager`; tests inject a fake that records order).
    var speechOverride: SegmentSpeaker?
    private var speech: SegmentSpeaker { speechOverride ?? ttsManager }
    private var generationTask: Task<Void, Never>?
    /// Ordered speech queue (M03): sentences and mood-only segments share it, so a mood always applies at its place.
    private var segmentQueue: [SpokenSegment] = []
    /// The mood of the last tag, waiting for the next segment (sentence) the buffer emits.
    private var pendingMood: MoodCue?
    private var actionFilter = ActionSpanFilter()
    private var speakingTask: Task<Void, Never>?
    /// The segment taken off the queue whose synthesis has not returned yet (its ticket; nil = none). It covers the moment
    /// between a segment leaving the queue and `speech.isSynthesizing` turning true inside `speak`.
    private var segmentInWork: Int?
    private var segmentTickets = 0
    /// A segment is in synthesis or waiting for it.
    private var speechHasWork: Bool { segmentInWork != nil || speech.isSynthesizing || !segmentQueue.isEmpty }
    /// Turn bookkeeping (revision, pending segments, completion). Every mutation re-publishes `state`.
    private var tracker = TurnTracker() {
        didSet {
            if state != tracker.phase {
                state = tracker.phase
                notePhase(String(describing: state))
                sttManager.silenceArming.setListening(state == .listening)
                if state == .listening { prepareBackchannels() }
            }
        }
    }
    /// X03: ordered phase/turn-end events (`speaking`, `end:interrupted:bargeIn`, `listening`, ...) with monotonic ms,
    /// capped; the harness `pipeline.phaseTrace` reports it so a barge-in sequence can be asserted.
    private(set) var phaseTrace: [(ms: Double, label: String)] = []
    func notePhase(_ label: String) {
        phaseTrace.append((FileLogSink.monotonicMs(), label))
        if phaseTrace.count > 200 { phaseTrace.removeFirst(phaseTrace.count - 200) }
    }
    /// Revision whose LLM stream is still running.
    private var generatingRevision: Int?
    private var turnRevision: Int { tracker.revision }
    #if DEBUG
    /// Turns started so far, for the harness's `wait_turn`.
    var debugTurnsBegun: Int { tracker.turnsBegun }
    /// C01 harness: the recogniser runs and its final transcripts are dropped (no turn, nothing in the history or the timeline).
    var debugDropFinals = false
    private(set) var debugDroppedFinals: [String] = []
    #endif
    private var cancellables = Set<AnyCancellable>()

    // A02b barge-in gate state.
    /// Accepted barge-ins; of which `selfInterrupts` happened while the harness said no user is speaking.
    private(set) var bargeIns = 0
    private(set) var selfInterrupts = 0
    /// Partials rejected by the gate / utterances dropped as echo (R3-10) / the last rejection reason.
    private(set) var gateRejects = 0
    private var lastGateRetryAt = 0.0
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
    /// Events of the turn's backend stream applied so far (R02: the router waits for this to match what it emitted).
    private(set) var eventsApplied = 0
    /// A mid-reply switch to the local model happened: the next segment that begins logs `[route] gap_ms`.
    private var gapPending = false
    private(set) var lastRouteGapMs: Int?
    /// M02/M03 wiring: the mood parser strips tags out of the token stream. Every mood event of the turn, in
    /// order, with the segment index it applies to (`[mood] event=happy@3 seg=1`). Cleared per turn.
    private var moodParser = MoodTagParser()
    /// The mood the face wears: set when the segment carrying it starts to play (never at parse time).
    @Published private(set) var currentMood: (mood: Mood, intensity: Int)?
    /// Every mood the face takes, at the moment it takes it (the face subscribes; M03).
    let moodEvents = PassthroughSubject<(mood: Mood, intensity: Int), Never>()
    /// The turn was cut short (barge-in, user tap, audio session loss, app resign). Drops pending moods first.
    let interruptEvents = PassthroughSubject<InterruptReason, Never>()
    /// The user's utterance ended (its final transcript), sent before the turn starts. The face chooses its thinking look from it.
    let utteranceEnded = PassthroughSubject<String, Never>()
    private(set) var moodLog: [String] = []
    /// `[mood] fire` records of the turn: segment, mood, monotonic ms, why (`playback`, `nospeech`, `silent`, `finished`).
    struct MoodFire: Equatable { var seg: Int; var mood: String; var atMs: Double; var reason: String }
    private(set) var moodFires: [MoodFire] = []
    private var firedSegments = Set<Int>()
    /// Segments whose first audio buffer was scheduled this turn (R3-12: read atomically on the MainActor).
    private(set) var segmentsBegun = 0
    private(set) var beganLog: [(seg: Int, atMs: Double)] = []
    private(set) var moodEventCount = 0
    /// Canonical form of the reply being generated (tags re-rendered as `[mood:x:n]`): the prefix another backend continues from.
    private var rawResponse = ""
    /// The model's text for the reply in flight, exactly as streamed: it is what the prompt shows for the reply afterwards.
    private var rawWire = ""
    private var writtenReply: String? {
        rawWire.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawWire
    }
    private var segmentsEmitted = 0
    /// What the model actually streamed this turn (before the parser), capped; harness `state.pipeline.lastRawStream`.
    private(set) var lastRawStream = ""
    /// True from a `.reasoning` event until the next token (R02 shows a 'remote thinking' chip).
    @Published private(set) var isReasoning = false
    /// M03 hook: clear the ThinkFilter and MoodTagParser (`expectTag: false` for `.continue`, fully re-armed for `.restart`).
    var onParserReset: ((ResetReason) -> Void)?
    /// Same clock as the file log's timestamps (monotonic ms since boot).
    static func monotonicMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
    enum InterruptReason: String { case user, bargeIn, audio, resign }
    /// Called with every sentence queued for speech (tests and the harness assert what is spoken).
    var segmentObserver: ((String) -> Void)?

    init() {
        setupCallbacks()
        setupIdleWork()
        llmManager.local.onTokensCounted = { [weak self] fresh, tokenizer in self?.keepCounts(fresh, tokenizer: tokenizer) }
        toolRegistry.register(lookTool)
        toolRegistry.register(memoryTool)
        toolRegistry.register(knowledgeTool)
        toolRegistry.register(calculateTool)
        llmManager.local.toolSource = { [unowned self] in self.toolRegistry.enabledSpecs() }
        lookTool.enabledProvider = { [weak self] in self?.lookAvailable() ?? false }
        if !Harness.isTestHost {
            lookAvailable = { [weak self] in self?.vision.isLookActive ?? false }
            _ = vision   // installs the vision gate on the camera and loads the projector when the camera mode wants it
        }
        // Forward partial transcript from STT manager
        sttManager.$partialResult
            .receive(on: DispatchQueue.main)
            .assign(to: &$partialTranscript)
        // Turn flow: the words settled so far are read by the model while the user is still speaking.
        sttManager.$partialResult
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in self?.partialChanged(text) }
            .store(in: &cancellables)
        llmManager.local.turnMarks = { [weak self] mark in self?.noteLLMMark(mark) }
    }

    var metrics: SystemMetrics?

    // MARK: - Perception loop (spec K)

    /// The job that sends the situation reports in perception mode.
    private(set) lazy var perceptionJob = PerceptionJob()
    /// The proactive turn in progress (from the report going out until the turn ends).
    private(set) var proactive: ProactiveTurn?
    /// When the user and the companion last exchanged words.
    private var lastExchangeAt: Date?

    /// A proactive turn can start now: listening, no turn, nobody speaking (the user, or the companion), and the history does not end with a user
    /// message (the report would stack on it).
    var proactiveReady: Bool {
        tracker.phase == .listening && !tracker.isTurnActive && proactive == nil && !sharedAudio.isSpeaking && !speechHasWork
            && sttManager.partialResult.isEmpty && conversationHistory.last?.role != .user
    }

    /// Sends the situation report as a user message through the normal reply path (tools, speech, face, barge-in and the timeline all work).
    /// The answer is held until it is clear whether it is `[quiet]` or speech: quiet drops the report from the history again, nothing is
    /// spoken; speech flows on, the report stays as the message before it and the line is an act. Returns the turn, nil when it could not start.
    @discardableResult
    func beginProactiveTurn(report: SituationReport, store: PerceptionStore = .shared) -> ProactiveTurn? {
        guard proactiveReady else { return nil }
        let now = report.now
        let message = ConversationMessage(role: .user, text: report.text, timestamp: now)
        let turn = ProactiveTurn(reportID: message.id, reportText: report.text, saidToday: PerceptionLoop.saidToday(store.snapshot.acts, now: now, timeZone: report.timeZone),
                                 suppressed: perceptionJob.suppressed)
        turn.decidedSpeak = perceptionJob.lastDecision?.answer == .speak
        proactive = turn
        conversationHistory.append(message)
        logger.info("[perception] proactive turn begins suppressed=\(turn.suppressed)")
        beginReply(proactive: turn) { [weak self] offerTools in self?.proactiveStream(turn, offerTools: offerTools) ?? AsyncThrowingStream { $0.finish() } }
        return turn
    }

    /// Step one of a report's answer (`PerceptionDecision`): the messages the proactive turn would send (the history, then the report) with the tools
    /// the turn offers, asked once as a plain request. nil when the remote model is not the one answering or the request failed: step two runs
    /// then, as the answer to a turn always has.
    private func decideReport(_ report: SituationReport) async -> PerceptionDecision.Result? {
        guard llmManager.backendOverride == nil, SettingsStore.shared.llm.mode == .perception else { return nil }
        let messages = (conversationHistory + [ConversationMessage(role: .user, text: report.text, timestamp: report.now)]).chatMessages
        let t0 = Date()
        do {
            let out = try await llmManager.remote.decide(messages: messages, tools: toolRegistry.enabledSpecs())
            return PerceptionDecision.Result(answer: PerceptionDecision.read(out.text), text: out.text, ms: Int(Date().timeIntervalSince(t0) * 1000), maxTokens: out.maxTokens)
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled { logger.warning("[perception.loop] decision request failed: \(error.localizedDescription)") }
            return nil
        }
    }

    /// The reply stream of a report turn (`ProactiveTurn.gated`).
    private func proactiveStream(_ turn: ProactiveTurn, offerTools: Bool) -> AsyncThrowingStream<LLMEvent, Error> {
        turn.gated(turn.path == .lowTemp ? lowTempStream() : replyStream(offerTools: offerTools))
    }

    /// The line of a decided report after two `[quiet]` answers of the turn: one plain request at the decision's lowest temperature with the turn's
    /// full `max_tokens`, its text the reply (the gate still reads it).
    private func lowTempStream() -> AsyncThrowingStream<LLMEvent, Error> {
        let messages = conversationHistory.chatMessages
        let tools = toolRegistry.enabledSpecs()
        let bound = llmManager.local.sampling.maxTokens
        return AsyncThrowingStream { c in
            let task = Task { @MainActor [weak self] in
                guard let self else { c.finish(); return }
                do {
                    let out = try await self.llmManager.remote.decide(messages: messages, tools: tools, maxTokens: bound)
                    c.yield(.token(out.text))
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    /// What a pass of a report turn starts from again (the buffers of the answer that was held).
    private func resetPassState() {
        generatingRevision = nil
        isReasoning = false
        currentResponse = ""; rawResponse = ""; rawWire = ""
        sentenceBuffer.reset(); actionFilter.reset(); pendingMood = nil
        moodParser.resetForNewTurn(expectTag: true)
    }

    /// The report turn's generation is over and nothing was spoken: the report leaves the history again (the history policy: a quiet report is
    /// not kept), nothing is saved, the turn ends.
    private func finishQuietTurn(_ turn: ProactiveTurn, revision: Int, reason: ProactiveGate.Reason) {
        resetPassState()
        removeReport(turn)
        turn.settle(.quiet(reason))
        proactive = nil
        _ = tracker.generationEnded(revision: revision)
        logger.info("[turn] end reason=quiet rev=\(revision) why=\(reason.rawValue)")
        idle.poke()
    }

    /// The report and everything after it (its tool steps) leave the history.
    private func removeReport(_ turn: ProactiveTurn) {
        if let i = conversationHistory.firstIndex(where: { $0.id == turn.reportID }) { conversationHistory.removeSubrange(i...) }
    }

    /// The report turn's reply is complete (generation, not yet its speech): what it did becomes an act. Called after the reply is in the history.
    private func settleProactive(_ turn: ProactiveTurn, words: String, raw: String?) {
        let store = PerceptionStore.shared
        if !words.isEmpty || replyMood != nil { perceptionJob.spokeVia = turn.path }
        if !words.isEmpty {
            store.acted(.said(words))
            turn.settle(.said(words))
        } else if let mood = replyMood?.split(separator: ":").first.map(String.init) {
            // Only a mood tag: a silent face change. The tag is the model's whole reply, kept in the history after the report.
            conversationHistory.append(ConversationMessage(role: .assistant, text: "", rawText: raw, timestamp: Date()))
            store.acted(.face(mood))
            turn.settle(.face(mood))
        } else {
            removeReport(turn)
            turn.settle(.quiet(.empty))
        }
    }

    /// A barge-in, a tap or an audio interruption ended the report turn: the report leaves the history (the user's words must not merge into it).
    /// What it had said so far is an act.
    private func abortProactive() {
        guard let turn = proactive else { return }
        let words = currentResponse.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty, turn.outcome == nil { PerceptionStore.shared.acted(.said(words)) }
        if turn.outcome == nil { removeReport(turn) }   // a reply that was settled stays with the report before it
        turn.settle(.interrupted)
        proactive = nil
    }

    /// The turn ended (played to its end): the companion finished speaking, the exchange is the time since.
    private func turnEndedComplete() {
        if proactive == nil { lastExchangeAt = Date() }
        proactive = nil
        if SettingsStore.shared.llm.mode == .perception, segmentsBegun > 0 { PerceptionStore.shared.spoke(at: Date()) }
        idle.poke()
    }

    // MARK: - Idle work (context plan 4.5)

    /// Background jobs that run in the breaks of the conversation.
    let idle = IdleWork()

    // MARK: - Memory (context plan 4.2, 4.3)

    /// The notes, summaries and facts the prompt can carry.
    let memoryContext = MemoryContext(store: TimelineRecorder.shared.store)
    private(set) lazy var localNoteWriter = LocalNoteWriter(provider: llmManager.local)
    private(set) lazy var remoteNoteWriter = RemoteNoteWriter(config: { SettingsStore.shared.llm.remote }, thinkingOff: { [unowned self] in self.llmManager.local.thinking == .off },
                                                                       window: { [unowned self] in self.llmManager.remoteWindowTokens() })

    /// Who writes the next note (4.3): the model that is answering. A remote conversation asks the remote model first and the local one
    /// writes it when the request fails; a local one is the local model's.
    func noteWriters(answeredBy route: String?) -> [NoteWriter] {
        var out: [NoteWriter] = []
        // The model that answered the exchanges writes the note: a reply the remote model gave goes to the remote model, one the local model gave
        // (a hedged turn the local answer won included) to the local model. With no reply row to say, the mode does.
        let remote = route.map { $0 == "remote" } ?? (SettingsStore.shared.llm.mode != .localOnly)
        if remote { out.append(remoteNoteWriter) }
        if llmManager.local.isReady && LocalModelPolicy.shouldLoad(mode: SettingsStore.shared.llm.mode) { out.append(localNoteWriter) }
        return out
    }

    /// Tokens of a text with the loaded tokenizer; with none, the bytes (never fewer than the tokens).
    func noteTokens(_ text: String) -> Int {
        llmManager.local.context?.tokenCountNow(text) ?? ContextBudget.estimate(text, charsPerToken: nil)
    }

    /// A compaction step is due or being built: it takes the second place before a note job does (4.5).
    func stepPending() async -> Bool {
        let local = llmManager.local
        guard local.background.mechanism != nil else { return false }
        if local.background.current != nil { return true }
        return await local.buildStep() != nil
    }

    #if DEBUG
    /// The clock of the scheduled summaries, moved by the harness (`rollup_clock`); nil = the real clock.
    var debugNow: Date?
    #endif
    private var rollupNow: Date? {
        #if DEBUG
        return debugNow
        #else
        return nil
        #endif
    }

    /// A note was saved: the prompt can carry it from the next step, and it gets its vector in a break.
    func notesWritten() {
        Task { @MainActor in
            await memoryContext.refresh()
            await timeline?.refreshStats()
            idle.poke()
        }
    }
    #if DEBUG
    /// Unit tests: the test host is not a foreground app.
    var debugAppActive: Bool?
    #endif

    private var appActive: Bool {
        #if DEBUG
        if let debugAppActive { return debugAppActive }
        #endif
        return UIApplication.shared.applicationState == .active
    }

    private var idleSignals: IdleSignals {
        IdleSignals(appActive: appActive,
                    llmGenerating: generatingRevision != nil || llmManager.local.isGenerating,
                    ttsSynthesising: speechHasWork,
                    turnInProgress: tracker.phase == .processing,
                    userSpeaking: !sttManager.partialResult.isEmpty && !sharedAudio.isSpeaking,
                    modelLoading: llmManager.local.isLoadingModel,
                    lowPower: PowerMonitor.shared.isLowPower,
                    cameraPreDecode: continuousFrames.active && SettingsStore.shared.llm.mode == .localOnly && llmManager.local.isVisionLoaded,
                    perception: SettingsStore.shared.llm.mode == .perception)
    }

    /// Search vectors are written in the breaks from here on (called once the models are up).
    func startMemorySearch(model: EmbedderModel = .shared) {
        guard !idle.jobs.contains(where: { $0 is EmbeddingJob }) else { return }
        idle.register(EmbeddingJob(store: TimelineRecorder.shared.store))
        // The topic phrases of the rules (context plan 4.13) are indexed in the same breaks: on save, at launch, after Erase memory, with a new embedder.
        idle.register(TopicIndexJob(store: TimelineRecorder.shared.store, model: model, phrases: { [weak self] in self?.topicPhrasesSource() ?? [] }))
        NotificationCenter.default.addObserver(forName: .topicPhrasesChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.idle.poke() }
        }
        PowerMonitor.shared.onChange = { [weak self] in self?.idle.evaluate() }
        idle.poke()
    }

    /// Every exchange is final (4.4): the reply played to its end or was cut by a barge-in or a tap, and the stored text has settled.
    private var exchangesFinal: Bool { !tracker.isTurnActive && generatingRevision == nil && !llmManager.local.isGenerating }

    /// The engine jobs of 4.4: the prewarm after a final reply, then the read for a due compaction step. They need the loaded model's
    /// conversation, so they are registered once the pipeline exists and read it through the provider.
    private func setupEngineJobs() {
        let local = llmManager.local
        idle.stopSnapshot = { [weak local] in
            guard let p = local?.background.progress else { return [:] }
            return ["done": p.done, "total": p.total]
        }
        local.background.messages = { [weak self] in self?.conversationHistory.chatMessages ?? [] }
        local.background.exchangesFinal = { [weak self] in self?.exchangesFinal ?? false }
        local.background.revision = { [weak self] in self?.historyRevision ?? 0 }
        local.background.breakSeconds = { [weak self] in self?.idle.breaks.mean }
        let final: () -> Bool = { [weak self] in self?.exchangesFinal ?? false }
        idle.register(PrewarmJob(engine: local, exchangesFinal: final))
        idle.register(BuildReadJob(engine: local, exchangesFinal: final))
        // Perception mode (spec K): the situation reports, before the note jobs. The Mac answers, so it holds no model.
        let job = perceptionJob
        job.inFlight = { [weak self] in self?.proactive != nil }
        job.ready = { [weak self] in self?.proactiveReady ?? false }
        job.lastExchange = { [weak self] in self?.lastExchangeAt }
        job.start = { [weak self] report in self?.beginProactiveTurn(report: report) != nil }
        job.decide = { [weak self] report in await self?.decideReport(report) }
        job.poke = { [weak self] in self?.idle.poke() }
        job.store.onEvent = { [weak job] in job?.eventArrived() }
        job.glance = { _ = await PerceptionSenses.shared.glance() }
        PerceptionSenses.factTexts = { [weak self] in self?.memoryContext.facts.map(\.text) ?? [] }
        idle.register(job)
        job.refreshTicker()
        NotificationCenter.default.addObserver(forName: .llmModeChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadSTTForMode() }
        }
        NotificationCenter.default.addObserver(forName: .llmModeChanged, object: nil, queue: .main) { [weak job] _ in
            MainActor.assumeIsolated { job?.refreshTicker() }
        }
        // The memory (4.2, 4.3): the prompt reads the notes through `memoryContext`, and the note job writes them in the breaks, after the
        // compaction read and before the embedding.
        local.memory = memoryContext
        memoryContext.autoCompact = { SettingsStore.shared.autoCompact(forModelID: SettingsStore.shared.activeModelID) }
        idle.register(NoteJob(store: TimelineRecorder.shared.store, writers: { [weak self] in self?.noteWriters(answeredBy: $0) ?? [] },
                              count: { [weak self] in self?.noteTokens($0) ?? ContextBudget.estimate($0, charsPerToken: nil) }, lastFinal: final,
                              stepPending: { [weak self] in await self?.stepPending() ?? false },
                              onWritten: { [weak self] in self?.notesWritten() },
                              rules: { RuleStore.shared.memoryTexts }, onRulesUsed: { RuleStore.shared.memoryUsed = $0 }))
        // Perception mode (spec section K): the reflection step runs after the note job, on the remote model, in the same breaks.
        idle.register(ReflectionJob(store: PerceptionStore.shared, enabled: { SettingsStore.shared.llm.mode == .perception },
                                    config: { SettingsStore.shared.llm.remote }, window: { [weak self] in self?.llmManager.remoteWindowTokens() ?? 0 },
                                    count: { [weak self] in self?.noteTokens($0) ?? ContextBudget.estimate($0, charsPerToken: nil) }, exchangeEnded: final,
                                    memory: { [weak self] in
                                        guard let self else { return "" }
                                        // The block the next remote request shows; with no chat yet (or after a reset) there is no request to work it out for, and
                                        // the block is every note and fact, as it is for a first exchange.
                                        let msgs = self.conversationHistory.chatMessages
                                        if msgs.contains(where: { $0.role != .system }) { return await self.llmManager.nextRemoteMemory(msgs)?.block.text ?? "" }
                                        guard self.memoryContext.enabled else { return "" }
                                        return ContextAssembler.block(entries: self.memoryContext.entries, facts: self.memoryContext.facts, firstVerbatimSeq: .max,
                                                                      allowed: .max, cost: { _ in 0 }).text
                                    },
                                    turnsSince: { (since: Date?) async -> [TimelineTurn] in (try? await TimelineRecorder.shared.store.exchangeTurns(since: since)) ?? [] },
                                    saveFacts: { [weak self] (lines: [(text: String, sourceSeq: Int64, ts: Date)]) async throws -> [String] in
                                        let saved = try await TimelineRecorder.shared.store.putFacts(lines).map(\.text)
                                        if !saved.isEmpty { self?.notesWritten() }
                                        return saved
                                    }))
        // The scheduled summaries (4.3) run last, in the breaks after the embedding.
        if let notes = idle.jobs.compactMap({ $0 as? NoteJob }).first {
            idle.register(RollupJob(store: TimelineRecorder.shared.store, writers: { [weak self] in self?.noteWriters(answeredBy: $0) ?? [] },
                                    limit: { await notes.size(for: $0).limit },
                                    count: { [weak self] in self?.noteTokens($0) ?? ContextBudget.estimate($0, charsPerToken: nil) },
                                    now: { [weak self] in self?.rollupNow ?? Date() }, period: { SettingsStore.shared.memory.summariseEvery },
                                    overflow: { [weak self] in self?.llmManager.overflowFirstVerbatimSeq() },
                                    stepPending: { [weak self] in await self?.stepPending() ?? false },
                                    onWritten: { [weak self] in self?.notesWritten() },
                                    rules: { RuleStore.shared.memoryTexts }, onRulesUsed: { RuleStore.shared.memoryUsed = $0 }))
        }
        llmManager.router.beforeLocalWarm = { [weak self] in await self?.idle.hedgeWarmupSettled() }
    }

    private func setupIdleWork() {
        idle.signals = { [weak self] in self?.idleSignals ?? IdleSignals(appActive: false) }
        setupEngineJobs()
        let nc = NotificationCenter.default
        nc.publisher(for: .conversationSetupChanged).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.idle.configurationChanged() }.store(in: &cancellables)
        nc.publisher(for: UIApplication.willResignActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.idle.appResignedActive() }.store(in: &cancellables)
        nc.publisher(for: UIApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.idle.evaluate() }.store(in: &cancellables)
        // The audio background mode is declared for perception mode (hearing with the screen off). The other modes do not listen in the
        // background: the mic stops when the app leaves the screen and comes back with it.
        nc.publisher(for: UIApplication.didEnterBackgroundNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !PerceptionSenses.isPerception, self.state == .listening else { return }
                self.stoppedForBackground = true
                self.stopListening()
            }.store(in: &cancellables)
        nc.publisher(for: UIApplication.willEnterForegroundNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.stoppedForBackground else { return }
                // The model's reload on return (`LocalLlamaProvider`'s own observer, which runs first) is timed against its budget; restarting
                // the voice-processing engine takes the main thread for half a second, so the mic comes back once the reload is over.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.llmManager.local.awaitReload()
                    // Gone to the background again during the reload: the flag stays set, so the next return restarts the mic.
                    guard self.stoppedForBackground, UIApplication.shared.applicationState != .background else { return }
                    self.stoppedForBackground = false
                    if self.state == .idle, self.isReady { self.startListening() }
                }
            }.store(in: &cancellables)
    }
    private var stoppedForBackground = false

    /// Perception mode loads the recogniser for the CPU (it must run with the screen off); the other modes load it as before. A mode change
    /// reloads it, one reload after another, and listening continues if it was on.
    private var sttReload: Task<Void, Never>?
    private func reloadSTTForMode() {
        let previous = sttReload
        sttReload = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.sttManager.needsReload else { return }
            let was = self.state == .listening
            if was { self.stopListening() }
            await self.sttManager.reload()
            if was, self.state == .idle, self.isReady { self.startListening() }
        }
    }

    /// The rows the prompt's memory block shows (the entries it holds and every row their spans cover): context plan 4.9
    /// leaves them out of search too, since they are in the prompt as that entry. The notes and memory block (C04, T05)
    /// set this; until they exist nothing is shown and it is empty.
    lazy var memoryShownRows: () -> [ClosedRange<Int64>] = { [unowned self] in self.llmManager.shownMemory().ranges }

    /// What search leaves out because the prompt already shows it: the live window and the memory block's spans.
    var searchExclusions: [ClosedRange<Int64>] { liveWindowRows + memoryShownRows() }

    /// What a search before the next request leaves out (4.9): the live window and the rows of the block THAT request will carry. On the remote path
    /// the request can rebuild its block (a step), so the rows its block no longer shows are findable for it and the rows it newly shows are not;
    /// the last request's block says neither. `conversation` is what the request will send (the utterance included).
    func searchExclusions(forNext conversation: [ChatMessage]) async -> [ClosedRange<Int64>] {
        guard SettingsStore.shared.llm.mode != .localOnly else { return searchExclusions }
        let part = await llmManager.nextRemoteMemory(conversation)
        return liveWindowRows + MemoryShown(parts: [part].compactMap { $0 }).ranges
    }

    /// Row numbers of the live window: search leaves it out.
    var liveWindowRows: [ClosedRange<Int64>] {
        Self.liveWindow(start: conversationHistory.compactMap(\.seq).min(), nextSeq: timeline?.nextSeq)
    }

    /// The rows from `start` to the newest saved one; none without a start or without a timeline.
    static func liveWindow(start: Int64?, nextSeq: Int64?) -> [ClosedRange<Int64>] {
        guard let start, let nextSeq else { return [] }
        return [start...max(start, nextSeq - 1)]
    }

    /// The rows the request will carry verbatim (what a search for it leaves out): on the remote path, from the first row its memory block leaves
    /// verbatim (the RAM history is trimmed only after a request), else the live window.
    func verbatimRowsOfNextRequest() async -> [ClosedRange<Int64>] {
        let part = SettingsStore.shared.llm.mode == .localOnly ? nil : await llmManager.nextRemoteMemory(conversationHistory.chatMessages)
        return Self.liveWindow(start: Self.firstVerbatim(request: part?.firstVerbatimSeq, ram: conversationHistory.compactMap(\.seq).min()), nextSeq: timeline?.nextSeq)
    }

    /// Where the rows a search leaves out begin: the first row the request carries verbatim when its block says (the RAM history is trimmed only
    /// after a request, so it can begin earlier), else the first row of the RAM history.
    static func firstVerbatim(request: Int64?, ram: Int64?) -> Int64? { request ?? ram }

    /// The saved conversation (context plan 4.8); nil = nothing is saved or restored.
    private(set) var timeline: TimelineRecorder?
    /// Last mood of the reply being generated (`happy:3`), saved with its row.
    private var replyMood: String?

    /// Opens the saved timeline and puts the conversation back where it stopped. Once per launch.
    func attachTimeline(_ recorder: TimelineRecorder) async {
        if let attaching { return await attaching.value }
        let task = Task { [weak self] in
            guard let self else { return }
            self.timeline = recorder
            recorder.onErase = { [weak self] in self?.clearConversation(); self?.idle.reset() }
            recorder.onErased = { [weak self] in Task { @MainActor in await self?.memoryContext.refresh() } }
            recorder.topicPhrases = self.topicPhrasesSource
            RuleStore.shared.writeTopicTexts = { [weak recorder] phrases in
                guard let store = recorder?.store else { return }
                let model = EmbedderModel.shared, embedder = MemoryEmbedder.shared
                await TopicIndex.indexOnSave(store: store, phrases: phrases, model: embedder.modelID,
                                             ready: { await MainActor.run { model.isLoaded } },
                                             embed: { try? await embedder.embed($0, query: false) })
            }
            await recorder.open()
            await self.memoryContext.refresh()
            // A topic rule whose row is missing at launch is indexed now (its vector follows in a break).
            if recorder.isOpen { _ = try? await recorder.store.syncTopicTexts(self.topicPhrasesSource()) }
            let restored = await recorder.restoreWindow(tokens: self.llmManager.local.contextTokens)
            // A turn taken while the store was being read comes after the restored ones, and only once.
            let live = Set(self.conversationHistory.map(\.id))
            self.conversationHistory = restored.filter { !live.contains($0.id) } + self.conversationHistory
            if self.lastExchangeAt == nil { self.lastExchangeAt = restored.last(where: { $0.role == .user })?.timestamp }
        }
        attaching = task
        await task.value
    }
    private var attaching: Task<Void, Never>?

    private func replyMeta(interrupted: Bool) -> TurnMeta {
        var meta = TurnMeta(mood: replyMood, model: activeRoute == "local" ? llmManager.effectiveModelID : SettingsStore.shared.llm.remote.modelName, route: activeRoute,
                            interrupted: interrupted ? true : nil)
        if proactive != nil { meta.proactive = true }
        return meta
    }

    func configure(llmModelPath: String?, trusted: Bool = true) async {
        followCamera()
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
        ttsManager.isLLMBusy = { [weak self] in self?.llmManager.local.isGenerating ?? false }
        llmManager.local.speechYield = { [weak self] in
            guard let self else { return 0 }
            return await SpeechPriority.waitWhileBehind { self.llmShouldYieldToSpeech() }
        }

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

        bootLLM = (llmModelPath, trusted)
        guard await loadLLMStage(path: llmModelPath, trusted: trusted) else { return }

        logger.info("[mem] boot_order=\(MemoryBudget.bootOrder.joined(separator: ",")) coreml_first=\(MemoryBudget.coreMLFirst(MemoryBudget.bootOrder))")
        loadingStatus = nil
        isReady = true
    }
    private var followingCamera = false
    /// Starts following Settings > Camera (idempotent). Boot calls it; so does the harness, which can run without a boot model.
    func followCamera() {
        guard !followingCamera else { return }
        followingCamera = true
        continuousFrames.follow(SettingsStore.shared)
        continuousFrames.onFrameEncoded = { [weak self] in self?.rollTick() }
    }

    /// The LLM path/trust the boot chose, kept for the Retry action.
    private var bootLLM: (path: String?, trusted: Bool) = (nil, true)

    /// Loads the boot LLM (metrics, memory budget, prompt measure). False = failed, `currentError` says why and the
    /// loading screen offers Retry.
    private func loadLLMStage(path: String?, trusted: Bool) async -> Bool {
        loadingStatus = "Loading language model..."
        guard let path else { return true }
        metrics?.beginTracking("LLM (llama.cpp)")
        do {
            try await MemoryBudget.measure("llm") { try await llmManager.loadModel(path: path, trusted: trusted) }
            MemoryBudget.llmModelBytes = llmManager.modelSizeBytes
            _ = await llmManager.measurePrompt()
        } catch {
            logger.error("LLM load failed: \(error.localizedDescription)")
            currentError = "LLM failed to load: \(error.localizedDescription)"
            loadingStatus = nil
            metrics?.endTracking("LLM (llama.cpp)")
            // Don't set isReady: stay on the loading screen with the error and a Retry action.
            return false
        }
        metrics?.endTracking("LLM (llama.cpp)")
        return true
    }

    /// D06 Retry after a failed boot load: forget a stale bad verdict on the file and load it again.
    func retryLLMLoad() async {
        guard !isReady, !isRetryingLLM else { return }
        isRetryingLLM = true
        defer { isRetryingLLM = false }
        if let p = bootLLM.path { ModelSentinel.shared.clearVerdict(path: p) }
        currentError = nil
        logger.info("[model] retry boot load path=\(((bootLLM.path ?? "-") as NSString).lastPathComponent)")
        guard await loadLLMStage(path: bootLLM.path, trusted: bootLLM.trusted) else { return }
        loadingStatus = nil
        isReady = true
    }
    @Published private(set) var isRetryingLLM = false

    func toggleListening() {
        idle.userInput()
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
        timeline?.recordReset()
        clearLiveWindow()
        idle.reset()
        // The rolled state went with the conversation: rebuild it now from the frames the encoder already holds, not at the next camera frame.
        rollTick()
    }

    /// Erase memory (Settings): stops the turn and empties the live window; the recorder deletes what was saved.
    private func clearConversation() {
        if state == .processing || state == .speaking {
            interrupt()
        }
        if state == .listening {
            stopListening()
        }
        clearLiveWindow()
    }

    private func clearLiveWindow() {
        conversationHistory.removeAll()
        remoteLedger.forget()
        removeWorkDirectory(); conversationID = UUID()
        llmManager.local.cancelWarm()
        continuousFrames.reset()
        llmManager.local.resetConversationState()
        llmManager.remoteCut.reset()
        reasoningSignals = 0; restartCount = 0; continueCount = 0; routeLog = []
        utteranceContext = nil
        currentTranscript = ""
        currentResponse = ""
        currentError = nil
    }

    #if DEBUG
    /// Unit tests: put the published state in a given phase without running a turn.
    func testSetState(_ s: PipelineState) { state = s }

    /// Counts the newest message's text once with the loaded tokenizer, so the window never tokenises it again (context plan 4.1):
    /// the live message keeps the count of the text the prompt carries, and the saved row (`rowText`, one utterance) gets its own in
    /// `meta.tokens` (the same number when the row is the whole message). With no model loaded the counts come from the server's
    /// usage instead (`countFromUsage`), or from the provider when the message is first needed.
    private func countTokens(rowText: String, seq: Int64?) {
        guard let counter = tokenCounter(), !conversationHistory.isEmpty else { return }
        let i = conversationHistory.count - 1
        let text = conversationHistory[i].rawText ?? conversationHistory[i].text
        let n = counter.count(text)
        // A message that carries an injected block (a merged one) is counted once, as its full prompt text: no words-only count.
        if !conversationHistory[i].carriesInjection {
            conversationHistory[i].tokens = n
            conversationHistory[i].tokenizer = counter.tokenizer
        }
        if let seq { timeline?.recordTokens(seq: seq, tokens: rowText == text ? n : counter.count(rowText), tokenizer: counter.tokenizer) }
    }

    /// The loaded model's tokenizer as a counter, nil with no model loaded.
    private func tokenCounter() -> (count: (String) -> Int, tokenizer: String)? {
        #if DEBUG
        if let c = debugTokenCounter { return c }
        #endif
        guard let ctx = llmManager.local.context, let tokenizer = llmManager.local.tokenizerID else { return nil }
        return ({ ctx.tokenCountNow($0) }, tokenizer)
    }
    #if DEBUG
    /// Unit tests: a tokenizer for the rows, with no model loaded.
    var debugTokenCounter: (count: (String) -> Int, tokenizer: String)?
    /// Unit tests: the count `handleUtterance` makes for the newest message.
    func debugCountLastMessage() { countTokens(rowText: conversationHistory.last?.text ?? "", seq: nil) }
    #endif

    /// A reply row saved when the reply was cut short gets its count like every other row.
    private func countRow(_ row: TimelineTurn?, text: String) {
        guard let row, let counter = tokenCounter() else { return }
        timeline?.recordTokens(seq: row.seq, tokens: counter.count(text), tokenizer: counter.tokenizer)
    }

    /// The previous remote turns' usage, to take a user message's count from the difference of two turns' `prompt_tokens`.
    private var remoteLedger = RemoteCountLedger()
    /// The newest saved user utterance, to know whether a live message is that one row or several merged.
    private var lastUserRow: (seq: Int64, text: String)?

    /// A remote reply with no local tokenizer loaded: counts from the server's reported usage (`RemoteCountLedger`), stored on the
    /// live messages and in the rows as `remote:<model>`.
    private func countFromUsage(replySeq: Int64?) {
        let last = conversationHistory.count - 1
        guard llmManager.local.context == nil, activeRoute == "remote", last >= 1, conversationHistory[last].role == .assistant,
              conversationHistory[last - 1].role == .user, let usage = llmManager.remoteIfBuilt?.lastStats.usage else {
            remoteLedger.forget()
            return
        }
        let stats = llmManager.remoteIfBuilt?.lastStats ?? RemoteTurnStats()
        let tokenizer = "remote:" + SettingsStore.shared.llm.remote.modelName
        let counted = remoteLedger.note(usage, thinks: stats.reasoningDeltas > 0 || llmManager.local.thinking == .on)
        if let r = counted.reply {
            conversationHistory[last].tokens = r; conversationHistory[last].tokenizer = tokenizer
            if let replySeq { timeline?.recordTokens(seq: replySeq, tokens: r, tokenizer: tokenizer) }
        }
        if let u = counted.user {
            conversationHistory[last - 1].tokens = u; conversationHistory[last - 1].tokenizer = tokenizer
            if let row = lastUserRow, conversationHistory[last - 1].seq == row.seq, conversationHistory[last - 1].text == row.text {
                timeline?.recordTokens(seq: row.seq, tokens: u, tokenizer: tokenizer)
            }
        }
    }

    /// The provider counted messages itself (another model's tokenizer, a message that had no count): keep the counts on the
    /// live messages so the next turn does not count them again.
    private func keepCounts(_ fresh: [(id: UUID, tokens: Int, content: String)], tokenizer: String) {
        for f in fresh {
            // Only a count of the very text the history message sends (a collapsed picture turn has different text).
            guard let i = conversationHistory.firstIndex(where: { $0.id == f.id }), conversationHistory[i].promptText == f.content else { continue }
            conversationHistory[i].tokens = f.tokens
            conversationHistory[i].tokenizer = tokenizer
        }
    }

    /// Harness `seed_history`: replaces the live window with `messages`, saved like live turns after a reset marker.
    func debugSeedHistory(_ messages: [(ConversationMessage.Role, String)]) {
        resetChat()
        conversationHistory = []
        for (role, text) in messages {
            let row = role == .user ? timeline?.recordUser(text) : timeline?.recordAssistant(text, raw: nil, meta: TurnMeta())
            conversationHistory.append(ConversationMessage(id: row?.id ?? UUID(), role: role, text: text, timestamp: row?.ts ?? Date(), seq: row?.seq))
            countTokens(rowText: text, seq: row?.seq)
        }
    }

    /// Harness hook: more messages after what the conversation holds, saved like live turns, with nothing reset (the break measurement stays).
    func debugAppendHistory(_ messages: [(ConversationMessage.Role, String)]) {
        for (role, text) in messages {
            let row = role == .user ? timeline?.recordUser(text) : timeline?.recordAssistant(text, raw: nil, meta: TurnMeta())
            conversationHistory.append(ConversationMessage(id: row?.id ?? UUID(), role: role, text: text, timestamp: row?.ts ?? Date(), seq: row?.seq))
            countTokens(rowText: text, seq: row?.seq)
        }
    }

    /// Harness `fill_window`: appends plain exchanges (saved like live turns, no model, no speech) until no message the prompt window keeps carries
    /// a topic-rules block, so the carrier is before the window start. The bound is the window arithmetic: the window cannot hold more than
    /// `H` exchanges (a message is at least one token), so one more than that ends it.
    func debugFillWindow(filler: String) async -> [String: Any] {
        let report = await llmManager.budgetReport()
        let bound = report.budget.historyRoom + 1
        var added = 0
        while added < bound, !(await topicBlocksInWindow()).isEmpty {
            for role in [ConversationMessage.Role.user, .assistant] {
                let text = "\(filler) \(added)"
                let row = role == .user ? timeline?.recordUser(text) : timeline?.recordAssistant(text, raw: nil, meta: TurnMeta())
                conversationHistory.append(ConversationMessage(id: row?.id ?? UUID(), role: role, text: text, timestamp: row?.ts ?? Date(), seq: row?.seq))
                countTokens(rowText: text, seq: row?.seq)
            }
            added += 1
        }
        let start = await llmManager.windowStart(conversation: conversationHistory.chatMessages, room: report.budget.historyRoom).start
        return ["added": added, "bound": bound, "historyRoom": report.budget.historyRoom,
                "start": start, "messages": conversationHistory.count, "carriedInWindow": await topicBlocksInWindow().count]
    }

    /// Harness hook: run a full turn from injected text, bypassing STT.
    func debugInjectUtterance(_ text: String) {
        if state == .idle { tracker.startListening() }
        handleUtterance(text)
    }

    /// Harness hook: the phase is listening without STT running (what `debugInjectUtterance` leaves), so a proactive turn can start.
    func debugEnterListeningPhase() { if state == .idle { tracker.startListening() } }

    /// Harness hook: the mic feeds the ASR. `debugInjectUtterance` leaves the phase at `.listening` without STT running,
    /// so a phase check alone cannot tell; this starts STT whenever it is not capturing (a no-op while it is).
    func debugEnsureSTTListening() {
        if state == .idle { toggleListening() } else if state == .listening, !sttManager.isListening { startListening() }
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
        sttManager.echoPrefix = ""
        startNearEndMonitor()
    }

    private func stopListening() {
        nearEndTask?.cancel()
        nearEndTask = nil
        endNearEnd(restoreMs: 0)
        sttManager.stopListening()
        utteranceContext = nil
        cancelTurnWork()
        tracker.stopListening()
    }

    /// Cancels everything a turn owns (LLM, TTS, queue). Does not touch the tracker.
    private func cancelTurnWork() {
        toolLoop.cancel()
        remoteLedger.forget()
        // A reply cut while it was being generated is saved with what it had so far (it does not join the live window).
        if !currentResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let row = timeline?.recordAssistant(currentResponse, raw: writtenReply, meta: replyMeta(interrupted: true))
            countRow(row, text: writtenReply ?? currentResponse)
        }
        abortProactive()
        speech.stop()
        llmManager.cancel()
        generationTask?.cancel()
        generationTask = nil
        speakingTask?.cancel()
        speakingTask = nil
        segmentInWork = nil
        speakingBackchannel = false
        segmentQueue.removeAll()
        pendingMood = nil
        actionFilter.reset()
        sentenceBuffer.reset()
        currentResponse = ""
    }

    private func interrupt(_ reason: InterruptReason = .user) {
        if tracker.isTurnActive { notePhase("end:interrupted:\(reason.rawValue)") }   // before the tracker's own `listening`
        let was = tracker.interrupt()
        cancelTurnWork()
        endNearEnd(restoreMs: 0)   // nothing is playing any more: the next reply starts at full volume   // also drops every pending mood: an interrupted reply never changes the face afterwards
        if was {
            continuousFrames.replyEnded(interrupted: true)
            logger.info("[turn] end reason=interrupted cause=\(reason.rawValue) rev=\(tracker.revision)")
            interruptEvents.send(reason)
            idle.replyBecameFinal()   // cut short: final, and the break begins
        }
        // Don't stop STT: mic stays open for barge-in. The ASR is NOT reset here: the interrupting words
        // must reach their own EOU; the ASR loop resets itself right after that EOU.
        sttManager.resetForNextUtterance()
    }

    // MARK: - Callbacks

    private func setupCallbacks() {
        // A01 (R2): the LLM has already aborted and waited for the in-flight decode; reset the turn.
        llmManager.onInterrupted = { [weak self] in
            guard let self, self.tracker.isTurnActive else { return }
            self.interrupt(.resign)
        }
        // G1 #8: backgrounding mid-speech cancelled the TTS; drop the rest of the turn too.
        ttsManager.onInterrupted = { [weak self] in
            guard let self, self.tracker.isTurnActive else { return }
            self.interrupt(.resign)
        }

        sttManager.onFirstPartial = { [weak self] in self?.noteFirstPartial() }
        llmManager.router.hooks = makeRouteHooks()
        sttManager.onSpeechDetected = { [weak self] in self?.speechDetected() ?? true }
        sttManager.onUtteranceCompleted = { [weak self] text in
            Task { @MainActor in
                #if DEBUG
                if let self, self.debugDropFinals {
                    // Dropped like a transcript that starts no turn: the recogniser and the utterance state are made ready for the next one.
                    self.debugDroppedFinals.append(text)
                    self.utteranceContext = nil
                    self.sttManager.resetForNextUtterance()
                    return
                }
                #endif
                self?.handleUtterance(text, fromASR: true)
            }
        }

        sharedAudio.onEngineInterrupted = { [weak self] reason in
            guard let self else { return }
            let hadTurn = self.tracker.audioInterrupted()
            self.cancelTurnWork()
            if hadTurn { self.interruptEvents.send(.audio) }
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

    // MARK: - Near-end speech (A02b)

    private var nearEnd = NearEndDetector()
    private var nearEndTask: Task<Void, Never>?

    /// Polls the post-AEC mic level while the assistant speaks. Level-only, so a voice over continuous playback is
    /// noticed (and the playback ducked) ~`nearEndMs` after it starts, whatever the recogniser is doing.
    private func startNearEndMonitor() {
        nearEndTask?.cancel()
        nearEndTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
                self?.nearEndTick()
            }
        }
    }

    private func nearEndTick() {
        let cfg = gate.config
        let now = CFAbsoluteTimeGetCurrent()
        if tracker.isTurnActive, now - lastGateRetryAt >= 0.1 { lastGateRetryAt = now; sttManager.retrySpeechDetected() }
        guard tracker.isTurnActive, sharedAudio.isSpeaking, sharedAudio.aecActive else {
            if nearEnd.ducked { endNearEnd(restoreMs: cfg.duckRestoreMs) }
            return
        }
        let anchor = max(sharedAudio.lastSpeechStartAt, sharedAudio.lastRestartAt)
        if anchor > 0, (now - anchor) * 1000 < cfg.graceMs { return }
        if sharedAudio.lastRestartAt != echoReturnRestartAt { echoReturn.reset(); echoReturnRestartAt = sharedAudio.lastRestartAt }
        if !nearEnd.ducked, let e = sharedAudio.bridge.levels.echoSample(hold: cfg.outputWindowMs / 1000, at: now) {
            echoReturn.record(bucket: e.bucket, input: e.input, output: e.output)
        }
        let run = sharedAudio.bridge.levels.alignedNearEnd(window: cfg.nearEndMs / 1000, hold: cfg.outputWindowMs / 1000,
                                                           margin: cfg.margin, floor: cfg.inputFloor, at: now)
        switch nearEnd.update(above: run.above, buckets: run.buckets, now: now, config: cfg) {
        case .duck:
            // Words already decoded are the assistant's echo; the word criterion and the turn text start after them.
            if utteranceContext?.startedDuringSpeech == true, utteranceContext?.gatePassed == false {
                sttManager.markEchoPrefix()
            }
            sharedAudio.setPlaybackGain(cfg.duckGain, rampMs: cfg.duckRampMs)
            logger.info("[barge] near-end speech: ducked gain=\(String(format: "%.2f", cfg.duckGain)) above=\(run.above)/\(run.buckets) echoReturn=\(echoReturn.value.map { String(format: "%.2f", $0) } ?? "none") prefixWords=\(sttManager.echoPrefix.split(separator: " ").count)")
        case .restore:
            sharedAudio.setPlaybackGain(1, rampMs: cfg.duckRestoreMs)
            logger.info("[barge] near-end speech ended unconfirmed: volume restored")
        case .expire:
            sharedAudio.setPlaybackGain(1, rampMs: cfg.duckRestoreMs)
            echoReturn.reset()
            logger.info("[barge] near-end speech never confirmed: volume restored, echo return measured again")
        case .none:
            break
        }
        if nearEnd.ducked, let onset = nearEnd.onsetAt, (now - onset) * 1000 >= cfg.sustainMs {
            let strong = sharedAudio.bridge.levels.alignedNearEnd(
                window: cfg.sustainMs / 1000, hold: cfg.outputWindowMs / 1000, margin: cfg.margin - cfg.sustainMargin,
                floor: max(cfg.inputFloor, cfg.sustainFloor), at: now)
            if NearEndDetector.isNearEnd(above: strong.above, buckets: strong.buckets) { sustainedBargeIn(onset: onset, run: strong) }
        }
    }

    /// The interrupting voice has stayed well above the expected echo: stop the reply now. Its words reach the next
    /// turn through their own end of utterance.
    private func sustainedBargeIn(onset: Double, run: (above: Int, buckets: Int)) {
        bargeIns += 1
        if noUserExpected { selfInterrupts += 1 }
        utteranceContext?.gatePassed = true
        bargeConfirmed = true
        idle.bargeInConfirmed()
        interrupt(.bargeIn)
        let latency = (CFAbsoluteTimeGetCurrent() - onset) * 1000
        lastBargeLatencyMs = latency
        logger.info("[barge] detected latency_ms=\(Int(latency)) by=level above=\(run.above)/\(run.buckets) self=\(noUserExpected)")
    }
    /// A level-confirmed interruption whose words have not reached their end of utterance yet.
    private var bargeConfirmed = false

    /// Ends a near-end episode: playback gain back to 1 (ramped, or at once) and the detector reset.
    private func endNearEnd(restoreMs: Double) {
        if nearEnd.ducked || sharedAudio.playbackGain < 1 { sharedAudio.setPlaybackGain(1, rampMs: restoreMs) }
        nearEnd.reset()
    }

    // MARK: - Barge-in gate (A02b)

    /// The configured gate, its margin taken above the echo measured at the mic (`EchoReturnEstimator`).
    private var gate: BargeGate {
        var cfg = SettingsStore.shared.audio.bargeConfig
        cfg.margin = echoReturn.gateMargin(cfg.margin)
        return BargeGate(config: cfg)
    }
    private var echoReturn = EchoReturnEstimator()
    private var echoReturnRestartAt: CFAbsoluteTime = 0
    var echoReturnLevel: Float? { echoReturn.value }

    /// First partial of an utterance: remember whether the assistant was (or just had been) speaking.
    private func noteFirstPartial() {
        backchannelTask?.cancel(); backchannelTask = nil   // rendering gives way to the user's words
        idle.speechStarted(playbackActive: sharedAudio.isSpeaking || tracker.phase == .speaking)
        llmManager.prewarmRemote()
        rollTick()
        let now = CFAbsoluteTimeGetCurrent()
        let end = sharedAudio.lastSpeechEndAt
        let since = end > 0 ? (now - end) * 1000 : nil
        let during = EchoGuard.startedDuringSpeech(
            phase: tracker.phase, playbackActive: sharedAudio.isSpeaking, msSincePlaybackEnd: since)
        var ctx = UtteranceContext(startedDuringSpeech: during)
        ctx.tailOnly = during && tracker.phase != .speaking && !sharedAudio.isSpeaking
        ctx.gatePassed = bargeConfirmed
        utteranceContext = ctx
        // A voice the level gate already confirmed as a barge-in is the user's, not the assistant's echo: its end of
        // utterance may come from silence too. Waiting for the model's own EOU alone left such an utterance open
        // forever when the model never fired one, and the interrupting words never became a turn.
        sttManager.silenceArming.setUtteranceDuringSpeech(SilenceArmingRule.startedDuringSpeech(during, bargeConfirmed: bargeConfirmed))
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
        // The recognizer can deliver the words seconds after they were spoken (busy phone), when a fixed trailing
        // window is already silent: the window reaches back to the start of this utterance.
        let sinceStart = firstPartialAt > 0 ? now - firstPartialAt + BargeGate.utteranceLeadSeconds : 0
        var window = min(max(g.config.inputWindowMs / 1000, sinceStart), PeakHoldRing.capacitySeconds - 0.1)
        // Input from inside the grace period (the first second of a reply or after an engine restart) is never judged:
        // its first echo bucket has no output before it yet, so it would clear the gate as if a voice had come in.
        let anchor = max(sharedAudio.lastSpeechStartAt, sharedAudio.lastRestartAt)
        window = BargeGate.judgedWindow(window, now: now, anchor: anchor, hold: g.config.outputWindowMs / 1000)
        let (inPeak, outPeak) = levels.alignedGateLevels(window: window, hold: g.config.outputWindowMs / 1000,
                                                         margin: g.config.margin, floor: g.config.inputFloor, at: now)
        lastGateInput = inPeak; lastGateOutput = outPeak; lastGateThreshold = g.threshold(outputPeak: outPeak)
        var verdict = g.evaluate(aecActive: sharedAudio.aecActive, now: now, lastTTSStart: sharedAudio.lastSpeechStartAt,
                                 lastRestart: sharedAudio.lastRestartAt, inputPeak: inPeak, outputPeak: outPeak)
        if verdict == nil, wasActive, turnReply.isOwnWords(sttManager.partialSinceOnset) { verdict = .ownWords }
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
        let onset = nearEnd.onsetAt   // `interrupt` ends the near-end episode
        interrupt(.bargeIn)
        // From when the interrupting voice began: the near-end onset, else the first partial (a continuous echo
        // utterance's first partial is long before the user spoke).
        let origin = onset ?? firstPartialAt
        let latency = (CFAbsoluteTimeGetCurrent() - (origin > 0 ? origin : now)) * 1000
        lastBargeLatencyMs = latency
        logger.info("[barge] detected latency_ms=\(Int(latency)) input=\(String(format: "%.2f", inPeak)) output=\(String(format: "%.2f", outPeak)) threshold=\(String(format: "%.2f", self.lastGateThreshold)) self=\(noUserExpected)")
        return true
    }

    // MARK: - Tools (spec 4I)

    let toolRegistry = ToolRegistry()
    let lookTool = LookTool()
    /// `search_memory`: the saved conversation outside the live window (always offered; its sources are in `VoicePipeline+MemoryTool`).
    private(set) lazy var memoryTool = MemoryTool(sources: memoryToolSources())
    /// `knowledge_search`: facts, from the web or the installed knowledge packs (always offered, registered after the memory tool).
    private(set) lazy var knowledgeTool = KnowledgeTool(sources: .init(
        webReady: KnowledgeTool.liveWebReady,
        web: KnowledgeTool.liveWeb(embedding: .live),
        offline: { try await KnowledgeLive.offline($0) }))
    /// `calculate`: exact arithmetic on the phone (always offered, registered after `knowledge_search`).
    let calculateTool = CalculateTool()
    private(set) lazy var toolLoop = ToolLoop(registry: toolRegistry)
    /// Wires the camera mode, the LLM mode and the projector (the vision gate, `look`'s `enabled`, the projector load).
    private(set) lazy var vision = VisionCoordinator(llm: llmManager)
    /// Whether `look` may be offered now (camera `onRequest` and the active path can see). Tests replace it.
    var lookAvailable: () -> Bool = { false }
    /// The capture `look` takes: the newest camera frame (or DEBUG fixture) and where it came from. Tests replace it.
    var lookFrame: @Sendable (Int) async -> (image: VisionImage, source: String)? = { side in
        let source = await MainActor.run { () -> String in
            #if DEBUG
            return CameraService.shared.fixtureNames == nil ? "camera" : "fixture"
            #else
            return "camera"
            #endif
        }
        return await CameraService.shared.newestFrameOffMain(maxSide: side).map { ($0, source) }
    }
    /// One id per conversation; its scratch directory is `ToolContext.workDirectory` (removed with the conversation).
    private(set) var conversationID = UUID()
    var workDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tool-work", isDirectory: true).appendingPathComponent(conversationID.uuidString, isDirectory: true)
    }
    private func removeWorkDirectory() { try? FileManager.default.removeItem(at: workDirectory) }
    /// Steps run in the last turn, in order: calls and results (harness `tool_state`, tests).
    private(set) var toolSteps: [(calls: [ToolCall], results: [ToolResult])] = []
    private(set) var toolTurns = 0

    private func toolContext() -> ToolContext {
        let dir = workDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let capture = lookFrame
        return ToolContext(capture: { await capture($0) }, networkAllowed: { !NetworkGate.shared.isOffline }, workDirectory: dir)
    }

    /// The reply stream of the turn: the whole history, with the enabled tools while rounds remain.
    private func replyStream(offerTools: Bool) -> AsyncThrowingStream<LLMEvent, Error> {
        // The route of this reply is the route of the backend that answers it: local only emits no route event, so it is set here, whatever the reply before it took.
        if let route = llmManager.fixedRoute { activeRoute = route }
        return llmManager.streamResponse(messages: conversationHistory.chatMessages, tools: offerTools ? toolRegistry.enabledSpecs() : [], renderTools: toolRegistry.enabledSpecs())
    }

    /// Images the next user turn carries (spec 4H); consumed by `handleUtterance`.
    var pendingImages: [VisionImage] = []

    /// Continuous camera frames (V05): follows Settings > Camera; each user turn carries the frames since the last reply.
    private(set) lazy var continuousFrames = ContinuousFrames(
        local: llmManager.local,
        llmMode: { SettingsStore.shared.llm.mode },
        // The encoder shares the GPU with synthesis: it stays out for the whole reply (thinking, speaking, until playback has
        // drained), not just while a sentence plays, or its encodes land in the gaps between sentences and make pauses.
        speechBusy: { [unowned self] in self.tracker.isTurnActive || self.llmShouldYieldToSpeech() || self.speech.isSynthesizing || self.sharedAudio.isSpeaking },
        // Frames are still captured while the model decodes, but none is encoded: encode and decode never start together.
        decodeBusy: { [unowned self] in self.llmManager.local.isGenerating || self.llmManager.local.warming })

    // MARK: Rolling decode (V05)

    /// What the rolling state is built on: the history before the next turn, the persona and attached images. Another value
    /// starts the state over.
    private var rollKey: Int {
        var h = Hasher()
        for m in conversationHistory { h.combine(m.id) }
        h.combine(llmManager.local.persona)
        h.combine(llmManager.local.alwaysRules)
        h.combine(llmManager.local.memoryPart?.block.text)
        for i in pendingImages { h.combine(i.id) }
        return h.finalize()
    }
    private var rollTask: Task<Void, Never>?

    /// Continuous mode on the local model, while the assistant is not busy: decodes the newest captured frame into the model's
    /// state, one frame at a time in the background (the decode runs in the model's own actor, never on the main thread), on top of
    /// the state the earlier frames left. The words of the turn, and the newest frame, are all that remain to decode at its end.
    /// The turn never waits for a step: it cancels one in flight (`handleUtterance`) and restores what finished steps left.
    private func rollTick() {
        guard rollTask == nil, !tracker.isTurnActive, !llmShouldYieldToSpeech(), !continuousFrames.isEncoding, !speech.isSynthesizing, segmentQueue.isEmpty, !sharedAudio.isSpeaking, SettingsStore.shared.llm.mode == .localOnly,
              conversationHistory.last?.role != .user, continuousFrames.active,
              llmManager.local.isVisionLoaded, !llmManager.local.isGenerating, !llmManager.local.warming else { return }
        let key = rollKey
        guard let step = continuousFrames.nextRoll(key: key) else { return }
        let frames = step.rolled + [step.next]
        var user = ConversationMessage(role: .user, text: "", images: frames)
        user.frameCount = frames.count + 1   // the turn adds its own newest frame
        let local = llmManager.local
        let before = local.warmCount
        guard local.preDecode(messages: (conversationHistory + [user]).chatMessages, params: local.sampling) else { return }
        logger.info("[vision] roll start frames=\(frames.count) history=\(conversationHistory.count)")
        rollTask = Task { @MainActor [weak self] in
            await local.finishWarm()
            guard let self else { return }
            self.rollTask = nil
            if local.warmCount > before {
                self.continuousFrames.commitRoll(step.next, key: key, rebuiltOn: step.restart ? step.rolled : nil)
                self.rollTick()
            }
        }
    }

    /// `fromASR`: a real end-of-utterance. The echo guard (R3-10) may drop it; injected text bypasses it.
    private func handleUtterance(_ rawText: String, fromASR: Bool = false) {
        // Perception mode (spec K): a final is a turn only while the companion is in conversation; otherwise it is overheard.
        let overheard = PerceptionSenses.isPerception && !PerceptionStore.shared.isAddressed
        if PerceptionSenses.isPerception { PerceptionSenses.shared.noteFinal(rawText, overheard: overheard) }
        if !overheard { idle.turnStarted() }
        // Turn flow clock: the final transcript is here now; the utterance ended when the recogniser decided so (an injected one ends now).
        let finalAt = Self.monotonicMs()
        let eouAt = sttManager.takeEouAtMs()
        let endAt = fromASR && eouAt > 0 && eouAt <= finalAt ? eouAt : finalAt
        var text = rawText
        if fromASR {
            // Words decoded before the interrupting voice began are the assistant's echo, not part of the turn.
            let spoken = STTManager.strip(rawText, prefix: sttManager.echoPrefix)
            sttManager.echoPrefix = ""
            guard !spoken.trimmingCharacters(in: .whitespaces).isEmpty else {
                utteranceContext = nil
                bargeConfirmed = false
                sttManager.silenceArming.setUtteranceDuringSpeech(false)
                sttManager.resetForNextUtterance()
                return
            }
            text = spoken
            let ctx = utteranceContext
            utteranceContext = nil
            bargeConfirmed = false
            sttManager.silenceArming.setUtteranceDuringSpeech(false)
            let g = gate
            // The end-of-utterance can arrive well over 2 s after a short word was spoken (slow recognition on a
            // warm phone), so the level is looked up over the whole utterance, not a fixed trailing 2 s.
            let sinceStart = firstPartialAt > 0 ? CFAbsoluteTimeGetCurrent() - firstPartialAt : 0
            let inPeak = sharedAudio.bridge.levels.inputPeak(
                window: min(max(2.0, sinceStart + 1.0), PeakHoldRing.capacitySeconds - 0.1))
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
        if overheard {
            PerceptionSenses.shared.heard(text)
            logger.info("[perception] overheard text=\(text)")
            sttManager.resetForNextUtterance()
            return
        }
        if PerceptionSenses.isPerception { PerceptionSenses.shared.userSpoke() }
        // If AI is still active, interrupt first
        if tracker.isTurnActive {
            interrupt()
        }
        guard tracker.phase == .listening else { return }
        // Perception mode: the user spoke to the companion, so its unprompted acts get their outcome.
        if SettingsStore.shared.llm.mode == .perception { perceptionJob.userAddressed(text) }
        lastExchangeAt = Date()

        // An interrupted turn leaves its user message dangling: merge instead of stacking user messages.
        // Images attached for this turn (harness `attach_image`; camera modes, V04/V05) ride on the user message.
        let row = timeline?.recordUser(text, image: !pendingImages.isEmpty)
        let merging = conversationHistory.last?.role == .user
        let frames = continuousFrames.takeTurnFrames(merging: merging, rollKey: pendingImages.isEmpty ? rollKey : nil)
        // A roll step in flight is cancelled: the turn does not wait for it. A read of the settled words is the turn's own work: it is waited for
        // (below, beside the recall) instead of read again from the start.
        let awaitingPrefill = partialPrefillRunning && llmManager.fixedRoute == "local"
        if llmManager.local.warming, !awaitingPrefill { llmManager.local.cancelWarm() }
        backchannelTask?.cancel(); backchannelTask = nil
        partialPrefillPending = nil
        var latency = TurnLatency(turn: tracker.turnsBegun + 1, text: text, endAt: endAt)
        latency.finalAt = finalAt
        latency.partialPrefill = partialPrefillRuns > partialPrefillRunsAtLastTurn
        partialPrefillRunsAtLastTurn = partialPrefillRuns
        pendingLatency = latency
        partialPrefilledWords = 0
        conversationHistory.appendUserMessage(text, images: pendingImages + frames, frameCount: frames.count, row: row)
        countTokens(rowText: text, seq: row?.seq)
        if let row { lastUserRow = (row.seq, text) }
        pendingImages = []
        conversationHistory.releaseOlderImagePixels()
        currentTranscript = text
        utteranceEnded.send(text)

        // Forward partial transcript
        partialTranscript = sttManager.partialResult

        // The ASR is reset by its own processing task right after the EOU (not here).
        sttManager.resetForNextUtterance()

        // The prompt is built after recall has had its say, so the block is in this turn's request.
        let local = llmManager.local
        beginReply(prepare: { [self] in
            async let prefilled: Void = { if awaitingPrefill { await local.finishWarm() } }()
            await recall(for: row)
            await prefilled
        }) { [weak self] offerTools in self?.replyStream(offerTools: offerTools) ?? AsyncThrowingStream { $0.finish() } }
        startBackchannel(for: text, revision: turnRevision)
    }

    // MARK: - Turn flow (conversation-feel plan, L4)

    /// The measured turns, newest last (harness `turn_latency`).
    private(set) var turnLatencies: [TurnLatency] = []
    private var pendingLatency: TurnLatency?
    private var latencyRevision: Int?
    /// Recent first-token latencies: what decides whether the wait is long enough for an acknowledgement.
    var latencyPredictor = LatencyPredictor()
    private var chooser = BackchannelChooser()
    var backchannelCache = BackchannelCache()
    private var backchannelTask: Task<Void, Never>?
    private var backchannelTicket = 0
    private var turnHasBackchannel = false
    /// The segment being spoken is the acknowledgement: a restart of the reply leaves it playing.
    private var speakingBackchannel = false
    /// Harness switch (on in the app): the read of the settled partial transcript, for the check that compares a turn with it to one without.
    var partialPrefillEnabled = true
    /// Words of the partial transcript the model has read (the last word is never read: it may still change), whether one is being read, and the
    /// settled words that arrived meanwhile.
    private(set) var partialPrefilledWords = 0
    private var partialPrefillTask: Task<Void, Never>?
    private var partialPrefillRunning: Bool { partialPrefillTask != nil }
    private var partialPrefillPending: (text: String, words: Int)?
    private(set) var partialPrefillRuns = 0
    private var partialPrefillRunsAtLastTurn = 0

    private func updateLatency(revision: Int, _ change: (inout TurnLatency) -> Void) {
        guard latencyRevision == revision, revision == turnRevision, !turnLatencies.isEmpty else { return }
        change(&turnLatencies[turnLatencies.count - 1])
    }

    private func noteLLMMark(_ mark: LocalLlamaProvider.TurnMark) {
        switch mark {
        case .prefillDone(let at): updateLatency(revision: turnRevision) { if $0.prefillDoneAt == nil { $0.prefillDoneAt = at } }
        case .firstToken(let at): noteFirstToken(at: at)
        }
    }

    private func noteFirstToken(at: Double) {
        var sample: Double?
        updateLatency(revision: turnRevision) {
            guard $0.firstTokenAt == nil else { return }
            $0.firstTokenAt = at
            $0.route = activeRoute
            sample = at - $0.endAt
        }
        if let sample { latencyPredictor.add(sample) }
    }

    /// Perception mode: the companion is talking (or just did), so what is said next is said to it until the next report is built.
    func noteCompanionSpoke() { if PerceptionSenses.isPerception { PerceptionStore.shared.spoke() } }

    private func noteSpeechStart(revision: Int) {
        updateLatency(revision: revision) { t in
            guard t.speechStartAt == nil else { return }
            t.speechStartAt = Self.monotonicMs()
            func ms(_ x: Double?) -> String { x.map { String(Int(($0 - t.endAt).rounded())) } ?? "-" }
            let afterFinal = t.firstTokenAt.flatMap { f in t.finalAt.map { String(Int((f - $0).rounded())) } } ?? "-"
            logger.info("[turn.latency] turn=\(t.turn) final=\(ms(t.finalAt)) prefill=\(ms(t.prefillDoneAt)) first_token=\(ms(t.firstTokenAt)) first_audio=\(ms(t.firstAudioAt)) speech_start=\(ms(t.speechStartAt)) first_token_after_final=\(afterFinal) partial_prefill=\(t.partialPrefill) route=\(t.route) backchannel=\(t.backchannel ?? "-") predicted=\(t.predictedWaitMs.map { String(Int($0)) } ?? "-")")
        }
    }

    // MARK: Acknowledgements

    func backchannelKey(_ phrase: String, voice: String? = nil) -> BackchannelKey {
        BackchannelKey(voice: voice ?? ttsManager.effectiveVoice, effect: sharedAudio.companionEffect, breathing: sharedAudio.breathing, model: ttsManager.modelKind, phrase: phrase)
    }

    /// Seconds each rendered acknowledgement plays for at the current speed.
    func backchannelDurations() -> [String: Double] {
        var out: [String: Double] = [:]
        let rate = SharedAudioEngine.clampRate(ttsManager.speed)
        for p in BackchannelForm.allPhrases {
            if let samples = backchannelCache.samples(for: backchannelKey(p)) {
                out[p] = SharedAudioEngine.playbackDuration(frames: samples.count, sampleRate: sharedAudio.ttsFormat.sampleRate, rate: rate)
            }
        }
        return out
    }

    /// Renders the acknowledgements the current voice settings do not have yet. Only between turns, and it gives way to a turn (cancelled at the
    /// first word of the next utterance).
    func prepareBackchannels() {
        guard backchannelTask == nil, ttsManager.canRender, !tracker.isTurnActive, !speechHasWork else { return }
        let voice = ttsManager.effectiveVoice
        let missing = BackchannelForm.allPhrases.filter { !backchannelCache.has(backchannelKey($0, voice: voice)) }
        guard !missing.isEmpty else { return }
        let keys = missing.map { backchannelKey($0, voice: voice) }
        backchannelTicket += 1
        let ticket = backchannelTicket
        backchannelTask = Task { @MainActor [weak self] in
            for key in keys {
                guard let self, !Task.isCancelled, !self.tracker.isTurnActive else { break }
                guard let samples = await self.ttsManager.render(key.phrase, voice: key.voice) else { break }
                guard !Task.isCancelled else { break }
                self.backchannelCache.store(samples, for: key)
                logger.info("[backchannel] rendered \(key.phrase) voice=\(key.voice) ms=\(Int(Double(samples.count) / self.sharedAudio.ttsFormat.sampleRate * 1000))")
            }
            if self?.backchannelTicket == ticket { self?.backchannelTask = nil }
        }
    }

    #if DEBUG
    /// Harness: renders what is missing and returns when it is all there (or could not be made).
    func debugRenderBackchannels() async {
        backchannelTask?.cancel()
        await backchannelTask?.value
        backchannelTask = nil
        prepareBackchannels()
        await backchannelTask?.value
    }
    #endif

    /// Right after the utterance ended and the reply was started: when the wait the recent turns predict is longer than an acknowledgement of this
    /// form plays for, it is queued ahead of the reply in the speech queue.
    private func startBackchannel(for text: String, revision: Int) {
        let form = BackchannelForm.classify(text)
        var predicted: Double?
        updateLatency(revision: revision) { predicted = latencyPredictor.predictedWait(elapsedMs: Self.monotonicMs() - $0.endAt); $0.predictedWaitMs = predicted }
        let (phrase, skip) = chooser.choose(form: form, predictedMs: predicted, durations: backchannelDurations(), pick: { Int.random(in: 0..<$0) })
        guard let phrase, let samples = backchannelCache.samples(for: backchannelKey(phrase)) else {
            updateLatency(revision: revision) { $0.backchannelSkip = skip?.rawValue }
            return
        }
        let seconds = SharedAudioEngine.playbackDuration(frames: samples.count, sampleRate: sharedAudio.ttsFormat.sampleRate, rate: SharedAudioEngine.clampRate(ttsManager.speed))
        updateLatency(revision: revision) { $0.backchannel = phrase; $0.backchannelMs = seconds * 1000 }
        guard tracker.segmentQueued(revision: revision) else { return }
        turnHasBackchannel = true
        segmentQueue.append(SpokenSegment(index: -1, text: phrase, moodAtStart: nil, rendered: samples))
        logger.info("[backchannel] queued \(phrase) form=\(form.rawValue) predicted_ms=\(Int(predicted ?? 0)) ms=\(Int(seconds * 1000))")
        processNextSegment(revision: revision)
    }

    // MARK: Read of the settled words

    /// Whether a read of the words so far may start: nothing else is using the model, the words are the user's, and the turn will be built from
    /// exactly this history plus them.
    private var partialPrefillAllowed: Bool {
        let local = llmManager.local
        guard partialPrefillEnabled, isReady, local.isReady, !tracker.isTurnActive, generatingRevision == nil, !local.isGenerating,
              conversationHistory.last?.role != .user, !continuousFrames.active, pendingImages.isEmpty else { return false }
        if let ctx = utteranceContext, ctx.startedDuringSpeech, !bargeConfirmed { return false }
        return true
    }

    private func partialChanged(_ raw: String) {
        if raw.isEmpty { partialPrefilledWords = 0; partialPrefillPending = nil; return }
        guard partialPrefillEnabled else { return }
        let words = STTManager.strip(raw, prefix: sttManager.echoPrefix).split(whereSeparator: \.isWhitespace)
        // The last word may still change: the words in front of it are settled.
        let settled = words.count - 1
        guard settled >= 1, settled > partialPrefilledWords else { return }
        let text = words.dropLast().joined(separator: " ")
        if partialPrefillRunning { partialPrefillPending = (text, settled); return }
        startPartialPrefill(text, words: settled)
    }

    private func startPartialPrefill(_ text: String, words: Int) {
        guard partialPrefillAllowed else { return }
        let local = llmManager.local
        let messages = (conversationHistory + [ConversationMessage(role: .user, text: text)]).chatMessages
        guard local.prefillPartial(messages: messages, params: local.sampling) else { return }
        partialPrefilledWords = words
        partialPrefillRuns += 1
        logger.info("[prefill.partial] start words=\(words)")
        partialPrefillTask = Task { @MainActor [weak self] in
            await local.finishWarm()
            guard let self else { return }
            var next = self.partialPrefillPending
            self.partialPrefillPending = nil
            while let n = next, n.words > self.partialPrefilledWords, self.partialPrefillAllowed, !Task.isCancelled {
                guard local.prefillPartial(messages: (self.conversationHistory + [ConversationMessage(role: .user, text: n.text)]).chatMessages, params: local.sampling) else { break }
                self.partialPrefilledWords = n.words
                self.partialPrefillRuns += 1
                logger.info("[prefill.partial] start words=\(n.words)")
                await local.finishWarm()
                next = self.partialPrefillPending
                self.partialPrefillPending = nil
            }
            self.partialPrefillTask = nil
        }
    }

    #if DEBUG
    /// Harness: forgets the last spoken acknowledgement and the measured turns.
    func debugResetTurnFlow() { chooser.reset(); turnLatencies = []; pendingLatency = nil; latencyRevision = nil }

    /// Harness: one partial transcript of the recogniser, handled at once (the published value reaches `partialChanged` through the main queue, later),
    /// then returns when no read of the settled words is running.
    func debugPartial(_ text: String) async {
        sttManager.partialResult = text
        partialChanged(text)
        await partialPrefillTask?.value
    }
    #endif

    // MARK: - Automatic recall (context plan 4.10)

    /// Gives a query its vector; when the call throws the turn uses full text only.
    var recallEmbedder: QueryEmbedding? = MemoryEmbedder.shared
    /// The Memory tab's switch.
    var recallEnabled: () -> Bool = { SettingsStore.shared.memory.autoRecall }
    /// Every saved topic phrase, on or off, for the search table's rows (context plan 4.13); a test sets its own.
    var topicPhrasesSource: () -> [TopicPhrase] = { RuleStore.shared.topicPhrases }
    /// The topic rules that are on (context plan 4.13); a test sets its own.
    var topicRulesSource: () -> [TopicRule] = { RuleStore.shared.topicRules }
    /// The topic rules this turn gates: those that are on and whose text is not in a message the prompt window keeps (`HistoryWindow.start`, as
    /// the free cells are measured). A topic rule is injected once per window; a message the window dropped no longer holds its rule, so it
    /// is injected again.
    func topicRulesForTurn() async -> [TopicRule] {
        let all = topicRulesSource()
        guard !all.isEmpty else { return [] }
        let carried = await topicBlocksInWindow()
        return all.filter { r in !carried.contains { $0.contains(r.text) } }
    }
    /// The topic-rules blocks of the messages the prompt window keeps.
    func topicBlocksInWindow() async -> [String] {
        let room = await llmManager.budgetReport().budget.historyRoom
        let start = await llmManager.windowStart(conversation: conversationHistory.chatMessages, room: room).start
        return conversationHistory.dropFirst(start).compactMap(\.rules)
    }
    /// What the last user turn's recall did.
    private(set) var lastRecall: RecallReport?

    /// The measurements of the model that will answer: the loaded phone model for `localOnly`, the configured endpoint
    /// otherwise (the remote answers first in `remotePreferredWithLocalFallback`).
    lazy var recallMeasurements: () -> ReadMeasurements = { [unowned self] in
        SettingsStore.shared.llm.mode == .localOnly ? llmManager.local.readMeasurements : (llmManager.remoteIfBuilt?.readMeasurements ?? ReadMeasurements())
    }
    /// What the remote endpoint reports for its window; nil asks the server. A test sets its own, so no unit test asks the real endpoint.
    var recallReportedWindow: ((RemoteServerConfig) async -> Int?)?
    /// The calibration the gate runs on (the committed file, in the bundle).
    var recallCalibration: RecallCalibration? = RecallCalibration.shipped
    /// The Memory tab's "Longest wait for memory": nil = automatic.
    var recallWaitSetting: () -> Double? = { SettingsStore.shared.memory.longestWaitSeconds }

    /// Runs recall for `query` (context plan 4.10): the gap rule and the term-kind rule over the saved turns outside what the prompt already
    /// shows, then the block within the ceiling of free cells and wait. `newest` is the saved row of the utterance, when the query is one.
    /// `survey`: also lists that many best rows by corrected score (the probe). When the embedding call throws nothing is searched.
    /// The topic rules (context plan 4.13) ride in the same search: `topics` are the rules to gate with the utterance (on, and not already in the
    /// window), `memory: false` leaves out the recalled memory (its switch is off). The rules take the ceiling first, whole and in list order;
    /// the recall block gets what is left.
    func recallReport(for query: String, newest: TimelineTurn? = nil, survey: Int = 0, memory: Bool = true, topics: [TopicRule] = []) async -> RecallReport {
        var report = RecallReport(query: query, seq: newest?.seq)
        RecallStatus.shared.autoWait = recallMeasurements().delays.median
        guard let timeline, timeline.isOpen else { report.skipped = "no timeline"; return report }
        let t0 = CACurrentMediaTime()
        var next = conversationHistory.chatMessages
        if newest == nil { next.append(ChatMessage(role: .user, content: query)) }
        let excluded = await searchExclusions(forNext: next)
        let out = await TimelineSearch(store: timeline.store, embedder: recallEmbedder)
            .recall(query, calibration: recallCalibration, excluding: excluded, newest: newest, survey: survey, memory: memory, topics: topics.map(\.id))
        report.searchMs = (CACurrentMediaTime() - t0) * 1000
        report.skipped = out.skipped
        report.rowsSearched = out.rowsSearched
        report.gap = out.decision.gap; report.spread = out.decision.spread; report.undefined = out.decision.undefined
        report.cut = recallCalibration?.cut ?? 0
        report.gapRows = out.gapRows.sorted(); report.termRows = out.termRows.sorted()
        report.passed = out.hits.count
        if Task.isCancelled { report.skipped = "cancelled"; return report }
        report.top = out.top.map { ["seq": $0.seq, "cosine": $0.cosine, "hub": $0.hub, "corrected": $0.corrected] }
        let matched = topics.filter { out.topicRefs.contains($0.id) }
        report.topicMatched = matched.map(\.id)
        report.topicGap = out.topicDecision.gap
        if !out.hits.isEmpty || !matched.isEmpty {
            var conversation = conversationHistory.chatMessages
            if newest == nil { conversation.append(ChatMessage(role: .user, content: query)) }
            let m = recallMeasurements()
            report.freeCells = await llmManager.recallBudget(conversation: conversation, reportedWindow: recallReportedWindow).free
            report.readSpeed = m.speed.tokensPerSecond
            report.waitSeconds = RecallCeiling.wait(user: recallWaitSetting(), median: m.delays.median)
            report.ceiling = RecallCeiling.tokens(freeCells: report.freeCells, readSpeed: report.readSpeed, wait: report.waitSeconds)
            let tokenizer = llmManager.local.context
            let hits = out.hits, ceiling = report.ceiling
            // Thousands of hits are counted off the main actor.
            if Task.isCancelled { report.skipped = "cancelled"; return report }
            let ruleTexts = matched.map(\.text)
            if !hits.isEmpty { RecallPipelineCounters.blocksBuilt += 1 }
            let (rules, block): (RulesBlock.TopicBuilt?, RecallBlock.Built?) = await Task.detached {
                let count: (String) -> Int = { tokenizer?.tokenCountNow($0) ?? RecallBlock.estimatedTokens($0) }
                let rules = RulesBlock.buildTopic(ruleTexts, ceiling: ceiling, count: count)
                return (rules, hits.isEmpty ? nil : RecallBlock.build(hits: hits, ceiling: ceiling - (rules?.tokens ?? 0), count: count))
            }.value
            report.rules = rules
            report.block = block
        }
        report.totalMs = (CACurrentMediaTime() - t0) * 1000
        return report
    }

    /// The whole recall (the query's embedding, the scan of every stored vector, the gate, the term-kind search and the block) under the one
    /// bound the user set: "Longest wait for memory" (4.7), or the model's median first-word delay while none is set. When it passes before
    /// the recall has finished, the turn goes on without recall (the search is cancelled and its result dropped) and nothing is waited for.
    /// With no wait set and none measured yet, no bound applies. The block's own `⌊v × w⌋` ceiling inside it is unchanged.
    private func recallWithinWait(for query: String, newest: TimelineTurn?, memory: Bool, topics: [TopicRule]) async -> RecallReport? {
        guard let wait = RecallCeiling.wait(user: recallWaitSetting(), median: recallMeasurements().delays.median) else {
            return await recallReport(for: query, newest: newest, memory: memory, topics: topics)   // no bound: the calling task's own cancellation reaches it
        }
        final class Race: @unchecked Sendable {
            var done = false
            var work: Task<Void, Never>?
            var timer: Task<Void, Never>?
            var cont: CheckedContinuation<RecallReport?, Never>?
            /// The first to finish decides; the other is cancelled (a finished search does not leave its timer sleeping, a late search does not go on).
            @MainActor func finish(_ report: RecallReport?) {
                guard !done else { return }
                done = true
                work?.cancel(); timer?.cancel()
                cont?.resume(returning: report)
            }
        }
        let race = Race()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<RecallReport?, Never>) in
                race.cont = cont
                race.work = Task { @MainActor in
                    let report = await self.recallReport(for: query, newest: newest, memory: memory, topics: topics)
                    race.finish(Task.isCancelled ? nil : report)
                }
                race.timer = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(wait))
                    if !Task.isCancelled { race.finish(nil) }
                }
            }
        } onCancel: {
            // The turn was cut (a barge-in, a newer utterance): the recall work goes with it.
            Task { @MainActor in race.finish(nil) }
        }
    }

    /// Runs before the reply to the newest user message starts: puts the recalled lines on that message and saves
    /// them on the row of the utterance they were searched for. A message that already carries a block keeps it.
    private func recall(for row: TimelineTurn?) async {
        guard let message = conversationHistory.last, message.role == .user else { return }
        let memoryOn = recallEnabled()
        let topics = await topicRulesForTurn()
        guard memoryOn || !topics.isEmpty else { lastRecall = RecallReport(skipped: "off", query: message.text, seq: row?.seq); return }
        // A message that already carries a block keeps it (the first block wins): its recalled lines and its topic rules are decided apart.
        let memory = memoryOn && message.recall == nil
        let rules = message.rules == nil ? topics : []
        guard memory || !rules.isEmpty else { lastRecall = RecallReport(skipped: "kept", query: message.text, seq: row?.seq); return }
        guard let report = await recallWithinWait(for: message.text, newest: row, memory: memory, topics: rules) else {
            lastRecall = RecallReport(skipped: "wait passed", query: message.text, seq: row?.seq)
            logger.info("[recall] skipped: the longest wait for memory passed before the search finished")
            return
        }
        // Only the message the search was run for takes the block: a newer utterance has its own turn.
        guard !Task.isCancelled, let i = conversationHistory.indices.last, conversationHistory[i].id == message.id,
              conversationHistory[i].text == message.text else { return }
        lastRecall = report
        if let r = report.rules {
            conversationHistory[i].rules = r.text
            // Its prompt text is more than its words now: counted once, as the whole, when the prompt is measured.
            conversationHistory[i].tokens = nil; conversationHistory[i].tokenizer = nil
            if let row { timeline?.attachRules(r.text, to: row) }
            logger.info("[recall] topic rules=\(r.rules.count) tokens=\(r.tokens)")
        }
        guard let block = report.block else { return }
        conversationHistory[i].recall = block.text
        // The count made when the message was accepted is of the words alone: what the model reads now has the block in front, and the provider
        // counts that once (`keepCounts` stores it against the prompt text).
        conversationHistory[i].tokens = nil; conversationHistory[i].tokenizer = nil
        if let row { timeline?.attachRecall(block.text, to: row) }
        logger.info("[recall] rows=\(block.rows.count) tokens=\(block.tokens) searched=\(report.rowsSearched) gap=\(report.gap.map { String(format: "%.2f", $0) } ?? "none") ms=\(Int(report.totalMs))")
    }

    #if DEBUG
    /// Harness `inject_assistant`: runs `text` through the real reply path (ThinkFilter -> MoodTagParser ->
    /// SentenceBuffer -> TTS -> face) as if the model had streamed it, `chunk` characters per token (0 = whole text),
    /// `delayMs` between tokens. No LLM and no user message: ground truth for mood timing.
    func debugInjectAssistant(_ text: String, chunk: Int, delayMs: Int = 0) {
        if state == .idle { tracker.startListening() }
        if tracker.isTurnActive { interrupt() }
        guard tracker.phase == .listening else { return }
        let pieces: [String] = chunk <= 0 ? [text] : stride(from: 0, to: text.count, by: chunk).map {
            let a = text.index(text.startIndex, offsetBy: $0), b = text.index(a, offsetBy: min(chunk, text.count - $0))
            return String(text[a..<b])
        }
        beginReply { _ in
            AsyncThrowingStream { c in
                let t = Task {
                    var think = ThinkFilter()
                    for piece in pieces {
                        if Task.isCancelled { break }
                        if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
                        let out = think.feed(piece)
                        if !out.isEmpty { c.yield(.token(out)) }
                    }
                    let tail = think.finish()
                    if !tail.isEmpty { c.yield(.token(tail)) }
                    c.finish()
                }
                c.onTermination = { _ in t.cancel() }
            }
        }
    }
    #endif

    /// Starts a reply turn: resets the per-turn state and streams `makeStream()` through the parser, the sentence
    /// buffer and the ordered speech queue.
    /// `prepare` runs first, inside the turn (a barge-in cancels it): the prompt is built once it has returned.
    private func beginReply(prepare: (@MainActor () async -> Void)? = nil, proactive turn: ProactiveTurn? = nil, _ makeStream: @escaping @MainActor (_ offerTools: Bool) -> AsyncThrowingStream<LLMEvent, Error>) {
        let myRevision = tracker.beginTurn()
        if turn == nil { perceptionJob.abandonDecision() }
        idle.turnStarted()
        if let p = pendingLatency {
            turnLatencies.append(p)
            latencyRevision = myRevision
            pendingLatency = nil
        } else {
            latencyRevision = nil
        }
        turnHasBackchannel = false
        bargeConfirmed = false
        eventsApplied = 0
        gapPending = false
        currentResponse = ""
        turnReply.reset()
        resetMoodForTurn()
        pendingToolCalls = nil
        toolSteps = []
        sentenceBuffer.reset()
        segmentQueue.removeAll()
        segmentInWork = nil
        updateClauseLimit()
        logger.info("[turn] begin rev=\(myRevision)")

        // Synchronous: the buffer calls back on this actor, inside `append`/`flush`, so no sentence can be
        // queued for a turn that was interrupted in between.
        sentenceBuffer.onSentenceReady = { [weak self] sentence in
            MainActor.assumeIsolated { self?.handleSentence(sentence, revision: myRevision) }
        }
        sentenceBuffer.speechRunsDry = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return false }
                return SpeechPriority.speechRunsDry(speechHasWork: self.speechHasWork, leadSeconds: self.speech.queuedLeadSeconds)
            }
        }

        generationTask = Task {
            if let prepare {
                await prepare()
                guard !Task.isCancelled, myRevision == turnRevision else { return }
            }
            generatingRevision = myRevision
            var rounds = ToolLoop.Rounds()
            // One pass per model reply; a pass that ends in tool calls runs them, puts the step in the history and
            // continues the reply (a fresh pass over the whole history) until it ends without calls.
            while true {
                pendingToolCalls = nil
                passTokens = 0
                let offer = rounds.offersTools
                do {
                    for try await event in makeStream(offer) {
                        guard !Task.isCancelled, myRevision == turnRevision else { break }
                        apply(event, revision: myRevision)
                    }
                } catch {
                    guard !Task.isCancelled, myRevision == turnRevision else { return }
                    logger.error("[llm.gen] stream failed: \(error.localizedDescription)")
                    currentError = "The model failed: \(error.localizedDescription)"
                }
                guard !Task.isCancelled, myRevision == turnRevision else { return }
                // A report answered with `[quiet]` (or a repeat, or while backing off) before anything was spoken: the turn ends silent.
                if let turn, let reason = turn.quiet {
                    // A decided report is not dropped on the model's `[quiet]`: the turn is asked again, then the low-temperature line.
                    if let next = PerceptionDecision.next(after: turn.path, quiet: reason, decidedSpeak: turn.decidedSpeak, suppressed: turn.suppressed) {
                        logger.info("[perception.loop] turn answered quiet after a speak decision: \(turn.path.rawValue) -> \(next.rawValue)")
                        turn.path = next; turn.quiet = nil
                        resetPassState(); generatingRevision = myRevision
                        continue
                    }
                    finishQuietTurn(turn, revision: myRevision, reason: reason); return
                }
                guard let calls = pendingToolCalls else { break }
                pendingToolCalls = nil
                guard offer else { logger.warning("[tool] calls ignored: no tool rounds left (\(calls.map(\.name).joined(separator: ",")))"); break }
                guard await runToolStep(calls, rounds: &rounds, revision: myRevision) else { return }
            }

            guard !Task.isCancelled, myRevision == turnRevision else { return }

            handle(moodParser.finishForSpeech())
            generatingRevision = nil
            flushSpeechText()
            // A tag with no text after it (or at the very end) is a mood-only segment: it fires when the
            // preceding audio has finished playing.
            if let cue = pendingMood {
                pendingMood = nil
                enqueue(SpokenSegment(index: segmentsEmitted, text: "", moodAtStart: cue), revision: myRevision)
            }

            // Only append non-empty assistant messages
            if !currentResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let raw = writtenReply
                let row = timeline?.recordAssistant(currentResponse, raw: raw, meta: replyMeta(interrupted: false))
                let assistantMessage = ConversationMessage(id: row?.id ?? UUID(), role: .assistant, text: currentResponse, rawText: raw,
                                                           timestamp: row?.ts ?? Date(), seq: row?.seq)
                conversationHistory.append(assistantMessage)
                countTokens(rowText: raw ?? currentResponse, seq: row?.seq)
                countFromUsage(replySeq: row?.seq)
                dropOutsideWindow()
            }
            if let turn { settleProactive(turn, words: currentResponse.trimmingCharacters(in: .whitespacesAndNewlines), raw: writtenReply) }
            // Clear so the partial response bubble disappears
            // (the response is now in conversationHistory)
            currentResponse = ""

            // The queue was counted synchronously during append/flush, so completion is decided here or
            // in the last segment's completion, whichever comes last.
            idle.poke()   // the reply is saved: work for the break that follows
            if tracker.generationEnded(revision: myRevision) != nil {
                continuousFrames.replyEnded()
                logger.info("[turn] end reason=complete rev=\(myRevision)")
                turnEndedComplete()
                idle.replyBecameFinal()
            } else {
                // Segments queued while the reply was still streaming: start speaking now.
                processNextSegment(revision: myRevision)
            }
        }
    }

    /// One backend event (decision 8). Tokens feed the reply and the sentence buffer; `.reasoning` is a signal
    /// only (never spoken, parsed or kept in history); resets follow the restart/continue contract.
    private func apply(_ event: LLMEvent, revision: Int) {
        eventsApplied += 1
        switch event {
        case .token(let token):
            if pendingToolCalls != nil { logger.info("[tool] token after calls dropped"); return }
            passTokens += 1
            if activeRoute != "local" { noteFirstToken(at: Self.monotonicMs()) }   // the local model's first token is marked by the provider itself
            isReasoning = false
            if lastRawStream.count < 4000 { lastRawStream += token }
            rawWire += token
            handle(moodParser.feed(token))
        case .reasoning:
            reasoningSignals += 1
            isReasoning = true
        case .toolCallStarted:
            break
        case .toolCalls(let calls):
            // The reply pauses here: the pass ends, the tool loop runs the step, the reply continues (`runToolStep`).
            // Nothing of the calls reaches the parsers, the speech queue or the transcript's reply.
            logger.info("[tool] calls=\(calls.map(\.name).joined(separator: ","))")
            if pendingToolCalls == nil { pendingToolCalls = calls }
        case .routeChanged(let to):
            activeRoute = to
            routeLog.append(to)
            if to == "local", segmentsBegun > 0 { gapPending = true; lastRouteGapMs = nil }
            logger.info("[llm.route] to=\(to)")
        case .reset(.restart):
            // Everything the turn produced so far is void: reply, buffered text and ALL unplayed segments.
            restartCount += 1
            isReasoning = false
            currentResponse = ""
            turnReply.reset()
            rawResponse = ""; rawWire = ""
            sentenceBuffer.reset()
            actionFilter.reset()
            pendingMood = nil
            moodParser.resetForNewTurn(expectTag: true)
            // The segment already handed to TTS is void too (R3-12): cancel its synthesis task and stop playback
            // (the epoch moves, so a frame still in flight is never scheduled), then release its tracker slot.
            var dropped = segmentQueue.count
            if speakingTask != nil, !speakingBackchannel {
                speakingTask?.cancel()
                speakingTask = nil
                segmentInWork = nil
                speech.stop()
                dropped += 1
            }
            tracker.segmentsDropped(revision: revision, count: dropped)
            segmentQueue.removeAll()
            onParserReset?(.restart)
            logger.info("[llm.reset] restart rev=\(revision)")
        case .reset(.continue):
            // Same reply, new source: parsers re-arm; sentence buffer, queued segments and mood stay.
            continueCount += 1
            isReasoning = false
            actionFilter.reset()
            moodParser.resetForNewTurn(expectTag: false)
            onParserReset?(.continue)
            logger.info("[llm.reset] continue rev=\(revision)")
        }
    }

    /// Calls requested by the pass in flight (nil = none).
    private var pendingToolCalls: [ToolCall]?
    /// The calls (and the text written before them) of the step the tool loop is running (nil between steps): what a tool bounds its result by (`toolStepCells`).
    private(set) var runningToolStep: (calls: [ToolCall], prose: String)?
    /// Tokens the pass in flight has put into the reply (a pass that is only a call has none: no mood is made up for it).
    private var passTokens = 0

    /// Runs one tool step between two passes of the reply. Text spoken before the calls is kept and spoken (it ends
    /// the sentence, then the face thinks while the tools run); the step enters the history as an assistant entry with
    /// its calls and one `tool` entry per result; the next pass starts with a fresh mood tag. Returns false when the
    /// turn ended meanwhile (barge-in, background): the step is dropped.
    private func runToolStep(_ calls: [ToolCall], rounds: inout ToolLoop.Rounds, revision: Int) async -> Bool {
        // A pass that is only a call has written nothing for the mood parser: finishing it would make up a neutral mood tag, which would
        // then sit in front of the call in the history. The step starts with the call, as the model wrote it.
        if passTokens > 0 { handle(moodParser.finishForSpeech()) }
        flushSpeechText()
        let prose = currentResponse.trimmingCharacters(in: .whitespacesAndNewlines)
        let proseRaw = writtenReply
        runningToolStep = (calls, proseRaw ?? prose)
        let results = await toolLoop.run(calls, context: toolContext())
        runningToolStep = nil
        guard !Task.isCancelled, revision == turnRevision else { logger.info("[tool] turn ended during the tools: step dropped"); return false }
        if proactive != nil, calls.contains(where: { $0.name == lookTool.name }) { PerceptionStore.shared.acted(.looked) }
        rounds.record(results)
        toolSteps.append((calls, results))
        toolTurns += 1
        // The call markup is stored apart (`toolCallText`); the spoken text keeps its mood tags for the next prompt.
        // Each result is saved as a row of its own, between the question and the reply, and restored with its exchange.
        let rows = timeline?.recordToolStep(calls: calls, results: results, prose: prose, rawProse: proseRaw,
                                            callText: llmManager.lastToolCallText) ?? []
        conversationHistory.appendToolStep(text: prose, rawText: proseRaw, calls: calls,
                                           callText: llmManager.lastToolCallText, results: results, rows: rows)
        countToolRows(rows)
        conversationHistory.releaseOlderImagePixels()
        currentResponse = ""
        rawResponse = ""; rawWire = ""
        moodParser.resetForNewTurn(expectTag: true)
        actionFilter.reset()
        return true
    }

    /// Every saved row of a tool step carries its count, like the user and reply rows (context plan 4.1).
    func countToolRows(_ rows: [TimelineTurn?]) {
        for row in rows { countRow(row, text: row?.text ?? "") }
    }

    // MARK: - Route switches (R02)

    func makeRouteHooks() -> RouteHooks {
        RouteHooks(
            settle: { [weak self] n in
                var spins = 0
                while let self, self.eventsApplied < n, spins < 600 {
                    spins += 1
                    if spins % 20 == 0 { try? await Task.sleep(for: .milliseconds(5)) } else { await Task.yield() }
                }
            },
            segmentsBegun: { [weak self] in self?.segmentsBegun ?? 0 },
            peekPrefix: { [weak self] in self?.continuationPrefix(commit: false) ?? "" },
            commitPrefix: { [weak self] in self?.continuationPrefix(commit: true) ?? "" },
            audioNearlyDrained: { [weak self] in self?.segmentQueue.isEmpty ?? true })
    }

    /// The reply so far as another backend continues it: the clean text and the mood tags already accepted (never
    /// raw wire text), cut at the last complete word. `commit` also removes that unfinished word from the sentence
    /// buffer and the visible reply, so the continuation re-produces it and every word reaches TTS exactly once.
    private func continuationPrefix(commit: Bool) -> String {
        var raw = rawResponse
        var partial = ""
        if let last = raw.last, !last.isWhitespace, raw.range(of: #"\[mood:[a-z_]+(:\d+)?\]$"#, options: .regularExpression) == nil {
            partial = raw.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? ""
        }
        if !partial.isEmpty { raw.removeLast(partial.count) }
        if commit, !partial.isEmpty {
            rawResponse = raw
            if let r = rawWire.range(of: partial, options: .backwards) { rawWire.removeSubrange(r.lowerBound...) }
            if currentResponse.hasSuffix(partial) { currentResponse.removeLast(partial.count) }
            if sentenceBuffer.trailingPartialWord == partial { sentenceBuffer.dropTrailingPartialWord() }
        }
        return raw
    }

    private func resetMoodForTurn() {
        moodParser.resetForNewTurn(expectTag: true)
        rawResponse = ""; rawWire = ""
        lastRawStream = ""
        moodLog = []
        replyMood = nil
        moodFires = []
        firedSegments = []
        segmentsBegun = 0
        beganLog = []
        pendingMood = nil
        actionFilter.reset()
        segmentsEmitted = 0
    }

    /// Parsed chunks of the reply: text goes to the visible reply and (minus `*stage directions*`) the sentence
    /// buffer, never a tag. A mood is logged and becomes `pendingMood`: it applies to the next segment the buffer
    /// emits and reaches the face when that segment starts to play.
    private func handle(_ chunks: [ParsedChunk]) {
        for chunk in chunks {
            switch chunk {
            case .text(let t):
                currentResponse += t
                turnReply.append(t)
                rawResponse += t
                sentenceBuffer.append(actionFilter.feed(t))
            case .mood(let m, let n):
                // A tag in the middle of a reply ends the sentence before it (that sentence keeps the earlier
                // mood), so the new mood belongs to what follows.
                flushSpeechText()
                moodEventCount += 1
                let entry = "\(m.rawValue)@\(n) seg=\(segmentsEmitted)"
                moodLog.append(entry)
                pendingMood = MoodCue(mood: m, intensity: n)
                replyMood = "\(m.rawValue):\(n)"
                rawResponse += "[mood:\(m.rawValue):\(n)]"
                logger.info("[mood] event=\(entry)")
            }
        }
    }

    /// Releases everything held for speech (an open `*` span, the sentence buffer) as sentences.
    private func flushSpeechText() {
        let tail = actionFilter.finish()
        if !tail.isEmpty { sentenceBuffer.append(tail) }
        sentenceBuffer.flush()
    }

    /// Short synthesis calls while synthesis is slower than real time (see `SpeechPriority.clauseLimit`).
    private func updateClauseLimit() {
        sentenceBuffer.clauseLimit = SpeechPriority.clauseLimit(rateIdle: ttsManager.rateIdle)
    }

    private func handleSentence(_ sentence: String, revision: Int) {
        let cue = pendingMood
        pendingMood = nil
        enqueue(SpokenSegment(index: segmentsEmitted, text: sentence, moodAtStart: cue), revision: revision)
    }

    private func enqueue(_ segment: SpokenSegment, revision: Int) {
        guard tracker.segmentQueued(revision: revision) else { return } // stale turn
        segmentsEmitted += 1
        if !segment.text.isEmpty { segmentObserver?(segment.text) }
        segmentQueue.append(segment)
        processNextSegment(revision: revision)
    }

    /// Harness only: the old behaviour (wait for each sentence to finish playing before synthesizing the next).
    var debugSerialTTS = false

    /// R3-12 + decision 2: the first buffer of the segment is scheduled on the player.
    private func segmentBegan(_ seg: SpokenSegment, revision: Int) {
        guard revision == turnRevision else { return }
        segmentsBegun += 1
        let now = Self.monotonicMs()
        updateLatency(revision: revision) { if $0.firstAudioAt == nil { $0.firstAudioAt = now } }
        beganLog.append((seg.index, now))
        logger.info("[tts] start seg=\(seg.index) begun=\(segmentsBegun)")
        if gapPending {
            // Silence between the last remote audio and the first local audio of a mid-reply switch (R3-13).
            gapPending = false
            let nowCF = CFAbsoluteTimeGetCurrent()
            let end = sharedAudio.lastSpeechEndAt, start = sharedAudio.lastSpeechStartAt
            var gap = 0.0
            if start > end, nowCF - start < 0.5 { gap = (start - end) * 1000 }
            else if end > 0, nowCF - end < 0.5 { gap = (nowCF - end) * 1000 }
            lastRouteGapMs = Int(gap)
            logger.info("[route] gap_ms=\(Int(gap))")
        }
    }

    /// The segment's mood reaches the face (once per segment). Called when its audio starts to sound, or, when it
    /// never will (nothing speakable, synthesis failed or timed out, the segment finished), as a fallback right then.
    private func fireMood(_ seg: SpokenSegment, revision: Int, reason: String) {
        guard revision == turnRevision, let cue = seg.moodAtStart, firedSegments.insert(seg.index).inserted else { return }
        let now = Self.monotonicMs()
        moodFires.append(MoodFire(seg: seg.index, mood: "\(cue.mood.rawValue):\(cue.intensity)", atMs: now, reason: reason))
        currentMood = (cue.mood, cue.intensity)
        moodEvents.send((cue.mood, cue.intensity))
        logger.info("[mood] fire seg=\(seg.index) mood=\(cue.mood.rawValue)@\(cue.intensity) at_ms=\(Int(now)) reason=\(reason)")
    }

    /// Speech has priority over decoding: the LLM waits while synthesis has work and little audio is queued (see
    /// `SpeechPriority`). Replaces the old "TTS waits for the whole reply" serialization, which delayed the first word
    /// by the full generation time and still left every later sentence to play catch-up.
    func llmShouldYieldToSpeech() -> Bool {
        return SpeechPriority.llmShouldYield(speechHasWork: speechHasWork, leadSeconds: speech.queuedLeadSeconds)
    }

    private func processNextSegment(revision myRevision: Int) {
        guard myRevision == turnRevision, speakingTask == nil, !segmentQueue.isEmpty else { return }
        let seg = segmentQueue.removeFirst()
        speakingBackchannel = seg.index < 0
        // The acknowledgement is spoken while the reply is still being thought: the phase stays `processing` (the face keeps thinking) until the reply's first segment.
        guard seg.index < 0 ? tracker.isTurnActive : tracker.segmentStarted(revision: myRevision) else { return }
        if seg.index < 0 || (seg.index == 0 && !turnHasBackchannel) { sharedAudio.beginReply() }   // the companion effect restarts its cycle with every reply (an acknowledgement before it is part of it)
        let epoch = speech.playbackEpoch
        segmentTickets += 1
        let ticket = segmentTickets
        segmentInWork = ticket
        speakingTask = Task {
            let alive: @MainActor () -> Bool = { [unowned self] in if Task.isCancelled { return false }; return myRevision == self.turnRevision }
            if let rendered = seg.rendered {
                // A cached acknowledgement: scheduled as it is behind whatever is queued, so the reply that follows it queues after it and never cuts it.
                let hooks = SegmentHooks(
                    onBegan: { [weak self] in self?.updateLatency(revision: myRevision) { $0.backchannelBeganAt = Self.monotonicMs() } },
                    onAudible: { [weak self] in self?.updateLatency(revision: myRevision) { $0.backchannelAudibleAt = Self.monotonicMs() } })
                _ = await speech.playRendered(rendered, epoch: epoch, hooks: hooks,
                                              onPlayedBack: { [weak self] in self?.updateLatency(revision: myRevision) { $0.backchannelPlayedBackAt = Self.monotonicMs() } })
                if segmentInWork == ticket { segmentInWork = nil }
                guard alive() else { return }
            } else if TTSText.normalize(seg.text).isEmpty {
                // Nothing to say (a trailing tag, `*sighs*`, emoji only): its mood fires when the audio before it is done.
                logger.info("[tts] skip seg=\(seg.index) reason=no-speakable-text")
                if segmentInWork == ticket { segmentInWork = nil }
                await speech.finishPlayback()
                guard alive() else { return }
                fireMood(seg, revision: myRevision, reason: "silent")
            } else {
                let hooks = SegmentHooks(
                    onBegan: { [weak self] in self?.segmentBegan(seg, revision: myRevision) },
                    onAudible: { [weak self] in
                        self?.fireMood(seg, revision: myRevision, reason: "playback")
                        self?.noteSpeechStart(revision: myRevision)
                        self?.noteCompanionSpoke()
                    })
                // Synthesis runs ahead of playback: with more sentences queued, return as soon as this one is
                // generated so the next is synthesized while this one plays (no per-sentence gap). The LLM decodes while
                // this runs and yields to it while the queued audio is short (`SpeechPriority`). The last sentence waits for playback.
                let stats = await speech.speak(seg.text, waitForPlayback: debugSerialTTS, epoch: epoch, hooks: hooks)
                if segmentInWork == ticket { segmentInWork = nil }
                guard alive() else { return }
                if stats.chunks == 0 { fireMood(seg, revision: myRevision, reason: "nospeech") }   // failed, timed out, skipped
            }
            if segmentQueue.isEmpty {
                // Wait for the tail to play, but only until the next sentence arrives: it is synthesized while this
                // one still plays (waiting for the end first would leave the player dry for its whole start-up).
                let completed = await speech.finishPlayback(until: { [unowned self] in !self.segmentQueue.isEmpty })
                guard alive() else { return }
                if completed { fireMood(seg, revision: myRevision, reason: "finished"); noteCompanionSpoke() }
                if !segmentQueue.isEmpty {   // more arrived while the tail played
                    _ = tracker.segmentFinished(revision: myRevision)
                    speakingTask = nil
                    processNextSegment(revision: myRevision)
                    return
                }
            }
            speakingTask = nil
            if tracker.segmentFinished(revision: myRevision) != nil {
                continuousFrames.replyEnded()
                logger.info("[turn] end reason=complete rev=\(myRevision)")
                turnEndedComplete()
                idle.replyBecameFinal()   // played to its end: final, and the break begins
                return
            }
            processNextSegment(revision: myRevision)
        }
    }

    /// A message leaves RAM when the window that was just used no longer holds it (context plan 4.1): everything in front of the
    /// message the newest prompt began at, by the providers that answered the last pass. It stays in the saved timeline.
    func dropOutsideWindow() {
        let starts = [llmManager.local.retainedID, llmManager.remoteIfBuilt == nil ? nil : llmManager.remoteCut.retainedID].compactMap { $0 }
        guard !starts.isEmpty else { return }
        // The earliest start of the paths that ran: a fallback to the other path must still find its window.
        let first = starts.compactMap { id in conversationHistory.firstIndex { $0.id == id } }.min()
        guard let first, first > 0 else { return }
        conversationHistory.removeFirst(first)
    }
}
