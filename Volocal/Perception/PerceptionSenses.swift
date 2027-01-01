import Combine
import Foundation
import UIKit

private let logger = VLog.logger("perception")

/// The phone's senses in perception mode (spec section K): every sense writes its one-line reading into `PerceptionStore.shared`, the sound
/// classifier reads the microphone audio the recogniser reads, and a camera glance is described by the remote model. Nothing here runs in
/// the other modes: the senses start when the LLM mode becomes `perception` and stop when it leaves.
@MainActor
final class PerceptionSenses: ObservableObject {
    static let shared = PerceptionSenses()
    /// The senses exist only once perception mode has been entered: the other modes never build a location, motion, calendar or health manager.
    private(set) static var current: PerceptionSenses?

    let store: PerceptionStore
    let location = LocationSense()
    let motion = MotionSense()
    let network = NetworkSense()
    let weather = WeatherSense()
    let contacts = ContactsSense()
    var contactsSense: ContactsSense? { contacts }
    /// The memory's facts, as lines (set by the pipeline): where the user's first name is found.
    static var factTexts: () -> [String] = { [] }
    /// The sound scene's current reading, as the speaker label needs it.
    private var scene = ""
    private(set) var senses: [any PerceptionSense] = []
    private(set) var running = false
    /// One more each time the senses are entered: a task left waiting from an earlier entry does nothing when it wakes.
    private var generation = 0
    private var entering: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var glancing: Task<GlanceOutcome, Never>?
    private var lastGlanceSequence = -1
    private(set) var lastGlanceError = ""
    /// How many finals were overheard, and the last (the store's log is cleared each time a report is built).
    private(set) var heardCount = 0
    private(set) var lastHeard = ""
    private(set) var lastHeardSpeaker = ""
    /// What `handleUtterance` decided for the last final, and the two times it decided on (the harness checks the rule against them).
    private(set) var lastFinal: (text: String, overheard: Bool, spoke: Date?, report: Date?)?
    func noteFinal(_ text: String, overheard: Bool) {
        lastFinal = (text, overheard, store.lastSpoke, store.snapshot.lastReport)
    }
    /// Poll tick for the readings the system gives no notification for.
    static let tickSeconds: TimeInterval = 60

    static var isPerception: Bool { SettingsStore.shared.llm.mode == .perception }

    init(store: PerceptionStore = .shared) {
        self.store = store
        Self.current = self
        location.onLocation = { [weak self] l in self?.weather.moved(to: l) }
        network.isAtHome = { [weak self] in self?.location.atHome ?? false }
        motion.onActivityChange = { [weak self] in self?.requestGlance() }
        senses = [location, CalendarSense(), motion, PhoneSense(), network, AudioRouteSense(), weather, HealthSense(), FocusSense(), PlayingSense(), PhotosSense(), contacts]
    }

    private static var modeWatch: AnyCancellable?
    /// Follows the LLM mode for the life of the app: the senses are built and started when the mode becomes perception, stopped when it leaves.
    static func watchMode(_ settings: SettingsStore = .shared) {
        guard modeWatch == nil else { return }
        modeWatch = settings.$llm.map(\.mode).removeDuplicates().sink { mode in
            Task { @MainActor in if mode == .perception { shared.enter() } else { current?.leave() } }
        }
    }

    /// A fresh install's state for what the senses learned (the harness `phone_reset`).
    static func forgetLearned() {
        UserDefaults.standard.removeObject(forKey: LocationSense.key)
        UserDefaults.standard.removeObject(forKey: NetworkSense.homeKey)
        current?.location.forget()
    }

    // MARK: Start and stop

    /// Asks for each permission in turn (the system shows one prompt at a time), starts each sense as soon as it is answered, and starts the
    /// sound classifier. Safe to call again while running.
    func enter() {
        guard !running else { return }
        running = true
        generation += 1
        let gen = generation
        let analyzer = SoundSceneAnalyzer { [weak self] text in
            Task { @MainActor in
                guard let self, self.running else { return }
                self.scene = text
                self.store.observe("sound", text)
                self.requestGlance()
            }
        }
        SenseAudioTap.shared.set(analyzer)
        entering = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await CameraService.shared.requestPermission()
            for s in self.senses {
                guard self.running else { return }
                await Self.awaitActive()   // a system prompt shows only over an active app
                guard self.running, self.generation == gen else { return }
                await s.requestAccess()
                guard self.running else { return }
                let word = s.word
                s.start { [weak self] text in self?.store.observe(word, text) }
                logger.info("[perception] sense \(word) access=\(s.access.state.rawValue) \(s.access.detail)")
            }
        }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.tickSeconds * 1e9))
                guard let self, self.running else { return }
                for s in self.senses { s.refresh() }
            }
        }
        logger.info("[perception] senses on")
    }

    /// Returns when the app is in front (at once when it is).
    private static func awaitActive() async {
        while UIApplication.shared.applicationState != .active {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                var token: NSObjectProtocol?
                token = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    if let t = token { NotificationCenter.default.removeObserver(t) }
                    c.resume()
                }
            }
        }
    }

    func leave() {
        guard running else { return }
        running = false
        entering?.cancel(); entering = nil
        ticker?.cancel(); ticker = nil
        glancing?.cancel(); glancing = nil
        SenseAudioTap.shared.set(nil)
        for s in senses { s.stop() }
        logger.info("[perception] senses off")
    }

    // MARK: Hearing

    /// A final transcript the companion was not spoken to with (spec: the overheard log). The loop is told through the store.
    func heard(_ text: String, at: Date = Date()) {
        heardCount += 1; lastHeard = text
        let who = SenseWording.speaker(userName: userName, scene: scene)
        lastHeardSpeaker = who
        store.overheard(text, speaker: who, at: at)
        requestGlance()
    }

    /// The user's first name when the memory has it (a fact such as `my name is Lance`), spelled as the contacts have it.
    var userName: String? { SenseWording.userName(fromFacts: Self.factTexts()).map { contacts.spelled($0) } }

    /// The user spoke (addressed or not): the room is looked at.
    func userSpoke() { requestGlance() }

    // MARK: Sight

    enum GlanceOutcome: Equatable, Sendable {
        case text(String)
        case none(String)
    }
    /// The text a glance is described with: the model is told what to give back.
    static let glancePrompt = "Describe what the camera sees in one sentence: who is there, what they are doing, the light."
    static let glanceRequest = "Describe the image."

    /// Takes a glance when none is in flight and the camera has a frame it has not described yet. The loop calls this once per report tick.
    func requestGlance() {
        guard running, glancing == nil else { return }
        Task { @MainActor in _ = await self.glance() }
    }

    /// One glance: the newest camera frame described by the remote model, written to the store. A glance already in flight is the answer to a
    /// second call. `force` describes the newest frame even if it was described before (the harness).
    func glance(force: Bool = false) async -> GlanceOutcome {
        if let g = glancing { return await g.value }
        let task = Task { @MainActor () -> GlanceOutcome in
            defer { self.glancing = nil }
            guard let (image, sequence) = await CameraService.shared.newestFrameAndSequence(maxSide: VisionImageSize.request) else {
                return .none("no camera frame (the camera is off, starting or not allowed)")
            }
            if !force, sequence == self.lastGlanceSequence { return .none("no new frame since the last glance") }
            let messages = [ChatMessage(role: .system, content: Self.glancePrompt),
                            ChatMessage(role: .user, content: Self.glanceRequest, images: [image])]
            var params = SamplingParams.voiceDefault
            params.temperature = 0.2
            params.maxTokens = 80
            let cfg = SettingsStore.shared.llm.remote
            do {
                let out = try await RemoteOpenAIProvider.complete(messages: messages, params: params, config: cfg, thinkingOff: true)
                let text = SituationReport.oneLine(out.text)
                guard !text.isEmpty else { return .none("the model gave no description") }
                self.lastGlanceSequence = sequence
                self.lastGlanceError = ""
                self.store.glanced(text)
                return .text(text)
            } catch {
                self.lastGlanceError = error.localizedDescription
                logger.error("[perception] glance failed: \(error.localizedDescription)")
                return .none("the glance request failed: \(error.localizedDescription)")
            }
        }
        glancing = task
        return await task.value
    }

    // MARK: State

    var json: [String: Any] {
        var per: [String: Any] = [:]
        for s in senses { per[s.word] = s.access.json }
        let snap = store.snapshot
        return ["running": running, "senses": per, "sound": SenseAudioTap.shared.isOn, "mode": SettingsStore.shared.llm.mode.rawValue,
                "readings": snap.readings.mapValues { ["text": $0.text, "at": $0.at.timeIntervalSince1970] as [String: Any] },
                "overheard": snap.overheard.map { ["time": $0.time.timeIntervalSince1970, "speaker": $0.speaker, "text": $0.text] as [String: Any] },
                "glance": snap.glance.map { ["time": $0.time.timeIntervalSince1970, "text": $0.text] as [String: Any] } ?? NSNull(),
                "lastSpoke": store.lastSpoke?.timeIntervalSince1970 ?? NSNull(), "lastReport": snap.lastReport?.timeIntervalSince1970 ?? NSNull(),
                "addressed": store.isAddressed, "heardCount": heardCount, "lastHeard": lastHeard, "lastHeardSpeaker": lastHeardSpeaker,
                "lastFinal": lastFinal.map { ["text": $0.text, "overheard": $0.overheard, "spoke": $0.spoke?.timeIntervalSince1970 ?? NSNull(), "report": $0.report?.timeIntervalSince1970 ?? NSNull()] as [String: Any] } ?? NSNull(), "lastGlanceError": lastGlanceError,
                "appState": ["active", "inactive", "background"][UIApplication.shared.applicationState.rawValue]]
    }
}
