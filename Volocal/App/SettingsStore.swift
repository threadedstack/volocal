import Combine
import Foundation

private let logger = VLog.logger("settings")

// MARK: - Value types

enum LLMMode: String, Codable, CaseIterable, Sendable {
    case localOnly                          // DEFAULT
    case remotePreferredWithLocalFallback
    case remoteOnly
    /// Perception mode: the always-on mode. The phone senses (microphone, camera, location, calendar, the rest) and writes situation reports;
    /// every inference, the spoken turns, the reports' answers and the reflection step, runs on the remote server's model. No chat model and no
    /// vision projector are loaded on the phone, and there is no local fallback. The rule that nothing is gated by local vs remote does not
    /// apply to this mode (the user, 2026-12-31).
    case perception

    /// True for the modes that answer on the remote server alone, with no local model loaded: remote only and perception.
    var isRemoteOnly: Bool { self == .remoteOnly || self == .perception }
}

/// Which dialect the remote endpoint speaks. `llamaCpp` adds the llama.cpp-only request fields (`top_k`,
/// `min_p`, `repeat_penalty`, `chat_template_kwargs`) that a strict OpenAI server would reject.
enum RemoteServerType: String, Codable, CaseIterable, Sendable {
    case llamaCpp
    case openAI
}

/// Remote OpenAI-compatible endpoint (spec 4A). `apiKey` is held in memory but is NEVER encoded: the store
/// keeps it in the Keychain (`CodingKeys` leaves it out).
struct RemoteServerConfig: Codable, Equatable, Sendable {
    var baseURL = "http://100.119.72.125:8080/v1"   // Mac on the tailnet; user-editable
    var modelName = "local"
    var apiKey = ""
    var timeoutSeconds: TimeInterval = 2.5
    var serverType: RemoteServerType = .llamaCpp
    /// The context window of this endpoint's model in tokens, used when the server does not report one; 0 = automatic (the
    /// loaded local model's size, context plan 4.1).
    var contextWindow = 0

    private enum CodingKeys: String, CodingKey { case baseURL, modelName, timeoutSeconds, serverType, contextWindow }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RemoteServerConfig()
        baseURL = c.lenient(String.self, .baseURL, d.baseURL)
        modelName = c.lenient(String.self, .modelName, d.modelName)
        timeoutSeconds = c.lenient(TimeInterval.self, .timeoutSeconds, d.timeoutSeconds)
        serverType = c.lenient(RemoteServerType.self, .serverType, d.serverType)
        contextWindow = c.lenient(Int.self, .contextWindow, d.contextWindow)
    }
}

struct LLMConfig: Codable, Equatable, Sendable {
    var mode: LLMMode = .localOnly
    /// Mirror of `SettingsStore.activeModelID` (spec 4A shape).
    var localModelID = ""
    /// Global default sampling; per-model values live in `SettingsStore.samplingByModelID`.
    var sampling = SamplingParams.voiceDefault
    var remote = RemoteServerConfig()
    /// Whether a thinking-capable model may emit a reasoning block (S02 Brain tab; off = the shipped default).
    var thinking: ThinkingMode = .off

    private enum CodingKeys: String, CodingKey { case mode, localModelID, sampling, remote, thinking }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = LLMConfig()
        mode = c.lenient(LLMMode.self, .mode, d.mode)
        localModelID = c.lenient(String.self, .localModelID, d.localModelID)
        sampling = c.lenient(SamplingParams.self, .sampling, d.sampling)
        remote = c.lenient(RemoteServerConfig.self, .remote, d.remote)
        thinking = c.lenient(ThinkingMode.self, .thinking, d.thinking)
    }
}

struct VoiceSettings: Codable, Equatable, Sendable {
    var voiceName = "alba"
    var speed = 1.0
    var eouDebounceMs = 300
    var companionEffect = true
    var breathing = true

    static let speedRange = SharedAudioEngine.rateRange
    static let eouRange = 150...1200

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VoiceSettings()
        voiceName = c.lenient(String.self, .voiceName, d.voiceName)
        speed = c.lenient(Double.self, .speed, d.speed)
        eouDebounceMs = min(max(c.lenient(Int.self, .eouDebounceMs, d.eouDebounceMs), Self.eouRange.lowerBound), Self.eouRange.upperBound)
        companionEffect = c.lenient(Bool.self, .companionEffect, d.companionEffect)
        breathing = c.lenient(Bool.self, .breathing, d.breathing)
    }
    private enum CodingKeys: String, CodingKey { case voiceName, speed, eouDebounceMs, companionEffect, breathing }
}

/// Which way the app may be held (F08). `auto` follows the device.
enum OrientationLock: String, Codable, CaseIterable, Sendable { case auto, portrait, landscape }

struct FaceSettings: Codable, Equatable, Sendable {
    var accentHex = "#4FC3F7"
    var transcript = false
    var metricsOverlay = false
    /// Seconds of silence before the face falls asleep; 0 = never ("off").
    var sleepAfterSec = 120
    var idleMotion = true
    var orientation = OrientationLock.auto

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FaceSettings()
        accentHex = c.lenient(String.self, .accentHex, d.accentHex)
        transcript = c.lenient(Bool.self, .transcript, d.transcript)
        metricsOverlay = c.lenient(Bool.self, .metricsOverlay, d.metricsOverlay)
        sleepAfterSec = c.lenient(Int.self, .sleepAfterSec, d.sleepAfterSec)
        idleMotion = c.lenient(Bool.self, .idleMotion, d.idleMotion)
        orientation = c.lenient(OrientationLock.self, .orientation, d.orientation)
    }
    private enum CodingKeys: String, CodingKey { case accentHex, transcript, metricsOverlay, sleepAfterSec, idleMotion, orientation }
}

/// Camera mode, which camera and the continuous-frame interval (spec 4H, V03).
struct CameraSettings: Codable, Equatable, Sendable {
    var mode: CameraMode = .onRequest
    var position: CameraPosition = .front
    /// Milliseconds between continuous frames.
    /// The default frame interval: the smallest the default model sustains with no drops (measured by `validation/v05.sh` on
    /// the iPhone; the script fails when `V05-rates.json` disagrees with this constant). One constant, used everywhere.
    static let defaultIntervalMs = 1000
    var intervalMs = CameraSettings.defaultIntervalMs

    static let intervalRange = 50...5000

    static func clampedInterval(_ ms: Int) -> Int { min(max(ms, intervalRange.lowerBound), intervalRange.upperBound) }

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CameraSettings()
        mode = c.lenient(CameraMode.self, .mode, d.mode)
        position = c.lenient(CameraPosition.self, .position, d.position)
        intervalMs = Self.clampedInterval(c.lenient(Int.self, .intervalMs, d.intervalMs))
    }
    private enum CodingKeys: String, CodingKey { case mode, position, intervalMs }
}

struct AudioSettings: Codable, Equatable, Sendable {
    /// Requested `AVAudioSession` IO buffer (AU01, R3-16).
    var preferredIOBufferMs = 10.0
    /// Barge-in gate (A02b): words of partial transcript, input floor and margin below the output peak
    /// (0...1 on the -60...-10 dB map), grace after TTS start / engine restart.
    var bargeMinWords = 3
    var bargeInputFloor = 0.15
    var bargeMargin = 0.15
    var bargeGraceMs = 1000.0
    /// Near-end speech detection and ducking (A02b): detection span, playback gain while ducked, hold before restoring.
    var bargeNearEndMs = 50.0
    var bargeDuckGain = 0.1
    var bargeDuckHoldMs = 1200.0

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AudioSettings()
        preferredIOBufferMs = c.lenient(Double.self, .preferredIOBufferMs, d.preferredIOBufferMs)
        bargeMinWords = c.lenient(Int.self, .bargeMinWords, d.bargeMinWords)
        bargeInputFloor = c.lenient(Double.self, .bargeInputFloor, d.bargeInputFloor)
        bargeMargin = c.lenient(Double.self, .bargeMargin, d.bargeMargin)
        bargeGraceMs = c.lenient(Double.self, .bargeGraceMs, d.bargeGraceMs)
        bargeNearEndMs = c.lenient(Double.self, .bargeNearEndMs, d.bargeNearEndMs)
        bargeDuckGain = c.lenient(Double.self, .bargeDuckGain, d.bargeDuckGain)
        bargeDuckHoldMs = c.lenient(Double.self, .bargeDuckHoldMs, d.bargeDuckHoldMs)
    }
    private enum CodingKeys: String, CodingKey {
        case preferredIOBufferMs, bargeMinWords, bargeInputFloor, bargeMargin, bargeGraceMs, bargeNearEndMs, bargeDuckGain, bargeDuckHoldMs
    }

    var bargeConfig: BargeGateConfig {
        var c = BargeGateConfig()
        c.minWords = bargeMinWords; c.inputFloor = Float(bargeInputFloor); c.margin = Float(bargeMargin); c.graceMs = bargeGraceMs
        c.nearEndMs = bargeNearEndMs; c.duckGain = Float(bargeDuckGain); c.duckHoldMs = bargeDuckHoldMs
        return c
    }
}

/// DEBUG-only knobs (harness). Persisted so a relaunch keeps them, ignored by Release code paths.
struct DebugSettings: Codable, Equatable, Sendable {
    /// M03: prefill the local assistant turn with `[mood:` so the first tag is forced (`debug.moodPrefill`, default on;
    /// off only for the compliance measurement and hostile-persona proofs). Release builds always prefill.
    var moodPrefill = true
    /// S06: divides every sleep timer so the sleepy phase is testable (`debug.sleepScale`).
    var sleepScale = 1.0

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DebugSettings()
        moodPrefill = c.lenient(Bool.self, .moodPrefill, d.moodPrefill)
        sleepScale = c.lenient(Double.self, .sleepScale, d.sleepScale)
    }
    private enum CodingKeys: String, CodingKey { case moodPrefill, sleepScale }
}

/// Written (and flushed) before a model loads with a context size the user chose, cleared once the model has produced a reply.
/// One found at launch means the previous process died with that size.
struct OverrideMarker: Codable, Equatable, Sendable {
    var modelID: String
    var value: Int
}

/// Memory tab switches (context plan 4.10).
struct MemorySettings: Codable, Equatable, Sendable {
    /// Automatic recall: before each reply the saved conversation is searched and the best matches are shown to the model.
    var autoRecall = true
    /// Longest wait for memory (item 11): the most seconds the user accepts the model reading recalled memory before it can
    /// reply. nil = auto: the running median of the first-word delay of this model's own normal turns.
    var longestWaitSeconds: Double?
    /// Summarise history every (4.3, 4.7): the length of the stretch a period summary covers. A period already summarised keeps its summary when this changes.
    var summariseEvery: RollupPeriod = .twoWeeks

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoRecall = c.lenient(Bool.self, .autoRecall, true)
        longestWaitSeconds = (try? c.decodeIfPresent(Double.self, forKey: .longestWaitSeconds)).flatMap { $0 }.flatMap { $0 > 0 ? $0 : nil }
        summariseEvery = c.lenient(RollupPeriod.self, .summariseEvery, .twoWeeks)
    }
    private enum CodingKeys: String, CodingKey { case autoRecall, longestWaitSeconds, summariseEvery }
}

/// The first-launch offer of the General knowledge pack (section 4 of the knowledge plan).
enum KnowledgeOffer: String, Codable, Sendable {
    /// The first-launch screen has not been shown: an app that was installed before the offer existed never gets it.
    case notShown
    /// The switch is on: General downloads in the background once the required models are on the phone.
    case on
    /// The switch is off, or the download was cancelled.
    case off
    /// General is installed.
    case finished
}

/// D06 crash-loop guard: written (and flushed) BEFORE a model load, cleared when the load returns. One found
/// at launch means the previous process died mid-load; `staleLaunches` counts consecutive such launches.
struct LoadingSentinel: Codable, Equatable, Sendable {
    var modelID: String
    var startedAt: Double
    var staleLaunches = 0

    init(modelID: String, startedAt: Double = Date().timeIntervalSince1970, staleLaunches: Int = 0) {
        self.modelID = modelID; self.startedAt = startedAt; self.staleLaunches = staleLaunches
    }
}

enum SettingsError: Error, Equatable, CustomStringConvertible {
    case unknownKey(String)
    case badValue(key: String, reason: String)

    var description: String {
        switch self {
        case .unknownKey(let k): return "unknown setting '\(k)'"
        case .badValue(let k, let r): return "bad value for '\(k)': \(r)"
        }
    }
}

extension KeyedDecodingContainer {
    /// A missing or malformed value falls back to `d` so one bad field never discards the whole file.
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key, _ d: T) -> T {
        (try? decodeIfPresent(type, forKey: key)) ?? d
    }
}

/// Decodes a `[String: T]` entry by entry: a malformed or outdated entry is dropped, the others are kept.
struct LenientDictionary<T: Decodable>: Decodable {
    var values: [String: T] = [:]
    private struct Box: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }
    init(from decoder: Decoder) throws {
        let boxes = try decoder.singleValueContainer().decode([String: Box].self)
        values = boxes.compactMapValues(\.value)
    }
}

extension KeyedDecodingContainer {
    func lenientDict<T: Decodable>(_ type: T.Type, _ key: Key) -> [String: T] {
        ((try? decodeIfPresent(LenientDictionary<T>.self, forKey: key))?.values) ?? [:]
    }
}

// MARK: - Persisted document

/// Exactly what `settings.json` holds. Secrets are not in here.
struct SettingsDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 4

    var schemaVersion = SettingsDocument.currentSchemaVersion
    var llm = LLMConfig()
    var voice = VoiceSettings()
    var face = FaceSettings()
    var camera = CameraSettings()
    var audio = AudioSettings()
    var debug = DebugSettings()
    var memory = MemorySettings()
    var activeModelID = ""
    var activePersonaID = ""
    var templateOverrideID = ""
    /// D01: opt-in online model-catalog refresh (never needed at boot; off by default).
    var catalogRefresh = false
    var knowledgeOffer = KnowledgeOffer.notShown
    var samplingByModelID: [String: SamplingParams] = [:]
    var ctxByModelID: [String: ContextInitParams] = [:]
    /// Auto-compact (context plan 4.7), per model: only the models it is switched off for are stored (the default is on).
    var autoCompactOffByModelID: [String: Bool] = [:]
    var loadingModelSentinel: LoadingSentinel?
    var loadingOverride: OverrideMarker?
    /// D06: the last model that finished loading; the fallback when the active one is marked bad.
    var lastGoodModelID = ""

    init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, llm, voice, face, camera, audio, debug, memory, activeModelID, activePersonaID, templateOverrideID, catalogRefresh, knowledgeOffer
        case samplingByModelID, ctxByModelID, autoCompactOffByModelID, loadingModelSentinel, loadingOverride, lastGoodModelID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SettingsDocument()
        schemaVersion = c.lenient(Int.self, .schemaVersion, d.schemaVersion)
        llm = c.lenient(LLMConfig.self, .llm, d.llm)
        voice = c.lenient(VoiceSettings.self, .voice, d.voice)
        face = c.lenient(FaceSettings.self, .face, d.face)
        camera = c.lenient(CameraSettings.self, .camera, d.camera)
        audio = c.lenient(AudioSettings.self, .audio, d.audio)
        debug = c.lenient(DebugSettings.self, .debug, d.debug)
        memory = c.lenient(MemorySettings.self, .memory, d.memory)
        activeModelID = c.lenient(String.self, .activeModelID, d.activeModelID)
        activePersonaID = c.lenient(String.self, .activePersonaID, d.activePersonaID)
        templateOverrideID = c.lenient(String.self, .templateOverrideID, d.templateOverrideID)
        catalogRefresh = c.lenient(Bool.self, .catalogRefresh, d.catalogRefresh)
        knowledgeOffer = c.lenient(KnowledgeOffer.self, .knowledgeOffer, d.knowledgeOffer)
        samplingByModelID = c.lenientDict(SamplingParams.self, .samplingByModelID)
        ctxByModelID = c.lenientDict(ContextInitParams.self, .ctxByModelID).mapValues { $0.normalized() }
        autoCompactOffByModelID = c.lenientDict(Bool.self, .autoCompactOffByModelID)
        loadingModelSentinel = (try? c.decodeIfPresent(LoadingSentinel.self, forKey: .loadingModelSentinel)) ?? nil
        loadingOverride = (try? c.decodeIfPresent(OverrideMarker.self, forKey: .loadingOverride)) ?? nil
        lastGoodModelID = c.lenient(String.self, .lastGoodModelID, d.lastGoodModelID)
    }
}

/// Schema migration hook. `migrate` upgrades a decoded JSON object one version at a time up to
/// `SettingsDocument.currentSchemaVersion`. Files written by a NEWER app are read best-effort (unknown keys
/// are ignored) and are backed up to settings.v<N>.json before the first save overwrites them.
enum SettingsMigration {
    static func migrate(_ json: [String: Any]) -> (json: [String: Any], from: Int) {
        var obj = json
        let from = (obj["schemaVersion"] as? Int) ?? 0
        var v = from
        while v < SettingsDocument.currentSchemaVersion {
            switch v {
            case 0: obj = v0ToV1(obj)
            case 1: obj = v1ToV2(obj)
            case 2: obj = v2ToV3(obj)
            case 3: obj = v3ToV4(obj)
            default: break
            }
            v += 1
            obj["schemaVersion"] = v
        }
        return (obj, from)
    }

    /// v1 -> v2 (S05): the end-of-utterance debounce is now applied. v1 stored an unapplied default of 640 ms while the
    /// recognizer ran at 300 ms, so that stored default becomes the 300 ms the app actually used.
    private static func v1ToV2(_ o: [String: Any]) -> [String: Any] {
        var out = o
        if var voice = o["voice"] as? [String: Any], (voice["eouDebounceMs"] as? Int) == 640 {
            voice["eouDebounceMs"] = 300
            out["voice"] = voice
        }
        return out
    }

    /// v2 -> v3 (A02b): the near-end detection span default went from 100 ms to 50 ms (the playback is ducked before the
    /// first interrupting word has gone by). A stored 100 is the old default saved by an earlier launch, so it becomes
    /// the new default; any other value was chosen by the user and stays.
    private static func v2ToV3(_ o: [String: Any]) -> [String: Any] {
        var out = o
        if var audio = o["audio"] as? [String: Any], (audio["bargeNearEndMs"] as? NSNumber)?.doubleValue == 100 {
            audio["bargeNearEndMs"] = 50.0
            out["audio"] = audio
        }
        return out
    }

    /// v3 -> v4: the context size is automatic per model unless the user sets it. A stored 2048 is the old fixed default (saved
    /// whenever another load setting of the model was changed), so it becomes automatic (0); any other stored size was chosen
    /// by the user and stays.
    private static func v3ToV4(_ o: [String: Any]) -> [String: Any] {
        var out = o
        if var ctx = o["ctxByModelID"] as? [String: Any] {
            for (id, v) in ctx { if var p = v as? [String: Any], (p["nCtx"] as? Int) == 2048 { p["nCtx"] = 0; ctx[id] = p } }
            out["ctxByModelID"] = ctx
        }
        return out
    }

    /// v0 (pre-versioned prototype): flat top-level keys `accent`, `voice`, `speed`, `model`, `persona`.
    private static func v0ToV1(_ o: [String: Any]) -> [String: Any] {
        var out = o
        var face = (o["face"] as? [String: Any]) ?? [:]
        var voice = (o["voice"] as? [String: Any]) ?? [:]
        if let accent = o["accent"] as? String { face["accentHex"] = accent; out["accent"] = nil }
        if let name = o["voice"] as? String { voice = ["voiceName": name] }
        if let speed = o["speed"] as? Double { voice["speed"] = speed; out["speed"] = nil }
        if let model = o["model"] as? String { out["activeModelID"] = model; out["model"] = nil }
        if let persona = o["persona"] as? String { out["activePersonaID"] = persona; out["persona"] = nil }
        out["face"] = face
        out["voice"] = voice
        return out
    }
}

// MARK: - Store

/// App settings (A06): one JSON document in `Application Support/settings.json` (atomic writes, schema
/// version + migration hook), the API key in the Keychain. Every mutation persists immediately, so a
/// terminate/crash right after never loses a change.
@MainActor
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()
    static let accountAPIKey = "remote.apiKey"

    @Published var llm: LLMConfig { didSet { llmChanged(old: oldValue) } }
    @Published var voice: VoiceSettings { didSet { save() } }
    @Published var face: FaceSettings { didSet { save() } }
    @Published var camera: CameraSettings { didSet { save() } }
    @Published var audio: AudioSettings { didSet { save() } }
    @Published var debug: DebugSettings { didSet { save() } }
    @Published var memory: MemorySettings { didSet { save() } }
    @Published var activeModelID: String { didSet {
        if llm.localModelID != activeModelID { llm.localModelID = activeModelID }
        // A chat-template choice belongs to the model it was made for: another model starts on its own template.
        if !oldValue.isEmpty, !templateOverrideID.isEmpty,
           (oldValue as NSString).lastPathComponent != (activeModelID as NSString).lastPathComponent { templateOverrideID = "" }
        save()
    } }
    @Published var activePersonaID: String { didSet { save() } }
    @Published var templateOverrideID: String { didSet { save() } }
    @Published var catalogRefresh: Bool { didSet { save() } }
    @Published var knowledgeOffer: KnowledgeOffer { didSet { save() } }
    @Published private(set) var samplingByModelID: [String: SamplingParams] { didSet { save() } }
    @Published private(set) var ctxByModelID: [String: ContextInitParams] { didSet { save() } }
    @Published private(set) var autoCompactOffByModelID: [String: Bool] { didSet { save() } }
    @Published private(set) var loadingModelSentinel: LoadingSentinel? { didSet { save() } }
    @Published private(set) var loadingOverride: OverrideMarker? { didSet { save() } }
    /// The context size the previous launch died with: it is back to automatic now and the user is told (`ModelSelector.noteContextRecovery`).
    private(set) var recoveredOverride: OverrideMarker?
    @Published var lastGoodModelID: String { didSet { save() } }

    let fileURL: URL
    let keychain: Keychain
    /// Schema version the file had on disk when loaded (nil = no file).
    private(set) var loadedVersion: Int?
    private(set) var migratedFrom: Int?
    /// True when the file existed but could not be parsed (defaults were used, the bad file kept aside).
    private(set) var recoveredFromCorruption = false
    /// The sentinel left by a previous process that died mid-load (D06).
    private(set) var staleSentinelAtLaunch: LoadingSentinel?
    private(set) var saveCount = 0
    private(set) var lastSaveError: String?
    private var keychainCache = ""
    /// Set when the Keychain read failed (not merely empty). The key is then unknown, not empty.
    @Published private(set) var keychainReadError: String?
    /// Why the stored remote config cannot be used (bad URL), nil when fine. Settings > Remote shows it inline.
    var remoteConfigProblem: String? { RemoteDiagnostics.validate(llm.remote) }
    private var loading = true
    /// Set when the file could not be read (not merely absent): never overwrite what we could not see.
    private var saveDisabled = false
    private var futureBackupDone = false

    nonisolated static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("settings.json")
    }

    init(fileURL: URL = SettingsStore.defaultFileURL, keychain: Keychain = .app) {
        self.fileURL = fileURL
        self.keychain = keychain
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var doc = SettingsDocument()
        var corrupt = false
        var version: Int?
        var from: Int?
        var readFailed = false
        var fileData: Data?
        do { fileData = try Data(contentsOf: fileURL) } catch {
            let ns = error as NSError
            let missing = (ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError))
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
            if !missing {
                readFailed = true
                logger.error("[settings] read failed, running on defaults without saving: \(error)")
            }
        }
        if let data = fileData {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               case let migrated = SettingsMigration.migrate(obj),
               let fixed = try? JSONSerialization.data(withJSONObject: migrated.json),
               let decoded = try? JSONDecoder().decode(SettingsDocument.self, from: fixed) {
                doc = decoded
                version = migrated.json["schemaVersion"] as? Int
                if migrated.from < SettingsDocument.currentSchemaVersion { from = migrated.from }
            } else {
                corrupt = true
                let aside = fileURL.deletingLastPathComponent().appendingPathComponent("settings.corrupt.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: fileURL, to: aside)
                logger.error("[settings] corrupt file moved aside, using defaults path=\(aside.lastPathComponent)")
            }
        }
        loadedVersion = version
        migratedFrom = from
        recoveredFromCorruption = corrupt

        var sentinel = doc.loadingModelSentinel
        if var s = sentinel {   // previous process died mid-load: count consecutive stale launches
            s.staleLaunches += 1
            sentinel = s
            staleSentinelAtLaunch = s
            logger.warning("[settings] stale loading sentinel model=\(s.modelID) staleLaunches=\(s.staleLaunches)")
        }

        llm = doc.llm
        voice = doc.voice
        face = doc.face
        camera = doc.camera
        audio = doc.audio
        debug = doc.debug
        memory = doc.memory
        activeModelID = doc.activeModelID
        activePersonaID = doc.activePersonaID
        templateOverrideID = doc.templateOverrideID
        catalogRefresh = doc.catalogRefresh
        knowledgeOffer = doc.knowledgeOffer
        samplingByModelID = doc.samplingByModelID
        ctxByModelID = doc.ctxByModelID
        autoCompactOffByModelID = doc.autoCompactOffByModelID
        loadingModelSentinel = sentinel
        lastGoodModelID = doc.lastGoodModelID
        if let m = doc.loadingOverride {   // the previous process died while running a model at the user's own context size
            var p = ctxByModelID[m.modelID] ?? ContextInitParams()
            p.nCtx = 0
            ctxByModelID[m.modelID] = p
            recoveredOverride = m
            logger.warning("[settings] previous launch died with context size \(m.value) on \(m.modelID): back to automatic")
        }
        loadingOverride = nil

        var key = ""
        do { key = try keychain.get(account: Self.accountAPIKey) ?? "" } catch {
            keychainReadError = "keychain read failed: \(error)"
            logger.error("[settings] \(keychainReadError ?? "") (API key unknown, not treated as empty)")
        }
        keychainCache = key
        llm.remote.apiKey = key
        if llm.localModelID.isEmpty && !activeModelID.isEmpty { llm.localModelID = activeModelID }

        loading = false
        if readFailed { saveDisabled = true }
        if let version {
            logger.info("[settings] loaded v=\(version) migratedFrom=\(from.map(String.init) ?? "none") path=\(fileURL.lastPathComponent) apiKeySet=\(!key.isEmpty)")
        } else {
            logger.info("[settings] loaded v=\(SettingsDocument.currentSchemaVersion) defaults=true corrupt=\(corrupt) path=\(fileURL.lastPathComponent)")
        }
        if !readFailed && (from != nil || version == nil || staleSentinelAtLaunch != nil || recoveredOverride != nil) { save() }
    }

    // MARK: Persistence

    var document: SettingsDocument {
        var d = SettingsDocument()
        d.llm = llm
        d.voice = voice
        d.face = face
        d.camera = camera
        d.audio = audio
        d.debug = debug
        d.memory = memory
        d.activeModelID = activeModelID
        d.activePersonaID = activePersonaID
        d.templateOverrideID = templateOverrideID
        d.catalogRefresh = catalogRefresh
        d.knowledgeOffer = knowledgeOffer
        d.samplingByModelID = samplingByModelID
        d.ctxByModelID = ctxByModelID
        d.autoCompactOffByModelID = autoCompactOffByModelID
        d.loadingModelSentinel = loadingModelSentinel
        d.loadingOverride = loadingOverride
        d.lastGoodModelID = lastGoodModelID
        return d
    }

    private func llmChanged(old: LLMConfig) {
        if llm.remote.apiKey != keychainCache {
            do {
                try keychain.set(llm.remote.apiKey, account: Self.accountAPIKey)
                keychainCache = llm.remote.apiKey
                keychainReadError = nil
                logger.info("[settings] apiKey stored in keychain set=\(!llm.remote.apiKey.isEmpty)")
            } catch {
                logger.error("[settings] keychain write failed \(error)")
            }
        }
        if llm.localModelID != activeModelID && llm.localModelID != old.localModelID { activeModelID = llm.localModelID }
        if llm.mode != old.mode { NotificationCenter.default.post(name: .llmModeChanged, object: nil) }
        save()
    }

    /// Writes the document atomically (temp file + rename). Failures are logged and kept in `lastSaveError`.
    func save() {
        guard !loading, !saveDisabled else { return }
        do {
            // A file written by a newer app is backed up once before this (older) schema overwrites it.
            if let v = loadedVersion, v > SettingsDocument.currentSchemaVersion, !futureBackupDone {
                let backup = fileURL.deletingLastPathComponent().appendingPathComponent("settings.v\(v).json")
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: fileURL, to: backup)
                futureBackupDone = true
                logger.warning("[settings] newer schema v\(v) backed up to \(backup.lastPathComponent) before downgrade save")
            }
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(document).write(to: fileURL, options: [.atomic])
            saveCount += 1
            lastSaveError = nil
        } catch {
            lastSaveError = "\(error)"
            logger.error("[settings] save failed \(error)")
        }
    }

    #if DEBUG
    /// Harness `phone_reset`: every setting back to the default of a fresh install, in one assignment of the default document.
    /// Covers llm.mode, llm.sampling, llm.thinking, llm.remote.* (base URL, model name, timeout, server type, context window), voice.*, face.*
    /// (accent, transcript, metrics overlay, sleep, idle motion, orientation), camera.* (mode, position, interval), audio.* (the barge gate and the
    /// IO buffer), debug.moodPrefill, debug.sleepScale, memory.* (autoRecall, longestWaitSeconds, summariseEvery), templateOverrideID, catalogRefresh,
    /// and the per-model sampling, context-size (n_ctx override) and auto-compact tables.
    /// Kept, because they are what the phone is installed with and not a setting a check changes: the selected model (`activeModelID`,
    /// `llm.localModelID`, `lastGoodModelID`), the remote API key (Keychain), the knowledge offer state, the persona choice (`activePersonaID`,
    /// reset by the persona store) and the load markers of the crash-loop guard.
    func resetToDefaults() {
        let d = SettingsDocument()
        var l = d.llm
        l.localModelID = activeModelID
        l.remote.apiKey = llm.remote.apiKey
        llm = l
        voice = d.voice
        face = d.face
        camera = d.camera
        audio = d.audio
        debug = d.debug
        memory = d.memory
        templateOverrideID = d.templateOverrideID
        catalogRefresh = d.catalogRefresh
        samplingByModelID = d.samplingByModelID
        ctxByModelID = d.ctxByModelID
        autoCompactOffByModelID = d.autoCompactOffByModelID
        save()
    }
    #endif

    // MARK: Per-model parameters

    func sampling(forModelID id: String) -> SamplingParams? { samplingByModelID[id] }
    func setSampling(_ p: SamplingParams?, forModelID id: String) { samplingByModelID[id] = p?.clamped() }
    func contextParams(forModelID id: String) -> ContextInitParams? { ctxByModelID[id] }
    func setContextParams(_ p: ContextInitParams?, forModelID id: String) { ctxByModelID[id] = p?.normalized() }
    /// Auto-compact (4.7): on unless the user switched it off for this model.
    func autoCompact(forModelID id: String) -> Bool { autoCompactOffByModelID[id] != true }
    func setAutoCompact(_ on: Bool, forModelID id: String) { autoCompactOffByModelID[id] = on ? nil : true }

    // MARK: Crash-loop sentinel (D06)

    /// `staleLaunches` (harness only) leaves the sentinel as if that many earlier launches had already died loading it.
    func beginLoading(modelID: String, staleLaunches: Int? = nil) {
        var s = LoadingSentinel(modelID: modelID)
        if let old = loadingModelSentinel, old.modelID == modelID { s.staleLaunches = old.staleLaunches }
        if let staleLaunches { s.staleLaunches = staleLaunches }
        loadingModelSentinel = s
        logger.info("[settings] sentinel begin model=\(modelID) staleLaunches=\(s.staleLaunches)")
    }

    /// Before a load at a size the user chose: the marker stays until the model has produced a reply (`endOverrideLoad`).
    func beginOverrideLoad(modelID: String) {
        guard let v = ctxByModelID[modelID]?.nCtx, v > 0 else { endOverrideLoad(); return }   // the newest load owns the marker
        loadingOverride = OverrideMarker(modelID: modelID, value: v)
        logger.info("[settings] override marker begin model=\(modelID) n_ctx=\(v)")
    }

    func endOverrideLoad() {
        guard loadingOverride != nil else { return }
        loadingOverride = nil
        logger.info("[settings] override marker cleared")
    }

    func endLoading() {
        guard loadingModelSentinel != nil else { return }
        loadingModelSentinel = nil
        logger.info("[settings] sentinel cleared")
    }

    /// Live TTS speed hook installed by `apply(to:)`.
    var speedObserver: ((Double) -> Void)?
    /// Live end-of-utterance hook installed by `apply(to:)` (S05).
    var eouObserver: ((Int) -> Void)?
    /// Live companion-voice hooks installed by `apply(to:)`; they write the engine's flags.
    var companionEffectObserver: ((Bool) -> Void)?
    var breathingObserver: ((Bool) -> Void)?

    // MARK: Applying to the pipeline

    /// Pushes the persisted choices into the live pipeline BEFORE `configure` loads the model: the active
    /// model's context/sampling parameters, the voice. Records the active model id on first run.
    func apply(to pipeline: VoicePipeline, modelID: String) {
        if activeModelID.isEmpty { activeModelID = modelID }
        let id = modelID
        if let ctx = contextParams(forModelID: id) { pipeline.llmManager.local.contextParams = ctx.normalized() }
        if let sampling = sampling(forModelID: id) { pipeline.llmManager.local.setSampling(sampling, userSet: true) }
        pipeline.llmManager.local.userTemplateID = templateOverrideID
        pipeline.llmManager.local.thinking = llm.thinking
        pipeline.ttsManager.selectedVoice = voice.voiceName
        pipeline.ttsManager.speed = voice.speed
        speedObserver = { [weak pipeline] speed in pipeline?.ttsManager.speed = speed }
        pipeline.sharedAudio.companionEffect = voice.companionEffect
        pipeline.sharedAudio.breathing = voice.breathing
        companionEffectObserver = { [weak pipeline] on in pipeline?.sharedAudio.companionEffect = on }
        breathingObserver = { [weak pipeline] on in pipeline?.sharedAudio.breathing = on }
        Task { await pipeline.sttManager.setEouDebounce(voice.eouDebounceMs) }
        eouObserver = { [weak pipeline] ms in if let stt = pipeline?.sttManager { Task { await stt.setEouDebounce(ms) } } }
        VoiceController.shared.attach(tts: pipeline.ttsManager, stt: pipeline.sttManager)
        logger.info("[settings] applied model=\(id) ctx=\(contextParams(forModelID: id) != nil) sampling=\(sampling(forModelID: id) != nil) voice=\(voice.voiceName)")
    }

    // MARK: Generic access (harness `set_setting` / `get_settings`, S-items)

    static let keys: [String] = [
        "llm.mode", "llm.localModelID", "llm.remote.baseURL", "llm.remote.modelName", "llm.remote.apiKey", "llm.remote.timeoutSeconds", "llm.remote.serverType", "llm.remote.contextWindow", "llm.thinking",
        "voice.voiceName", "voice.speed", "voice.eouDebounceMs", "voice.companionEffect", "voice.breathing",
        "face.accentHex", "face.transcript", "face.metricsOverlay", "face.sleepAfterSec", "face.idleMotion", "face.orientation",
        "camera.mode", "camera.position", "camera.intervalMs",
        "audio.preferredIOBufferMs", "audio.bargeMinWords", "audio.bargeInputFloor", "audio.bargeMargin", "audio.bargeGraceMs", "audio.bargeNearEndMs", "audio.bargeDuckGain", "audio.bargeDuckHoldMs", "debug.moodPrefill", "debug.sleepScale",
        "memory.autoRecall", "memory.longestWaitSeconds", "memory.summariseEvery",
        "activeModelID", "activePersonaID", "templateOverrideID", "catalogRefresh",
        "samplingByModelID.<id>", "ctxByModelID.<id>", "autoCompactByModelID.<id>",
    ]

    /// Sets one setting by dotted key with validation. `face.sleepAfterSec` accepts a number or "off" (= 0).
    func set(key: String, value: Any) throws {
        func bad(_ r: String) -> SettingsError { .badValue(key: key, reason: r) }
        func str() throws -> String { guard let s = value as? String else { throw bad("expected string") }; return s }
        func num() throws -> Double {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw bad("expected number") }
            return n.doubleValue
        }
        func bool() throws -> Bool {
            if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            if let s = value as? String, ["true", "false"].contains(s) { return s == "true" }
            throw bad("expected bool")
        }
        switch key {
        case "llm.mode":
            guard let m = LLMMode(rawValue: try str()) else { throw bad("one of \(LLMMode.allCases.map(\.rawValue))") }
            llm.mode = m
        case "llm.localModelID": activeModelID = try str()
        case "llm.remote.baseURL":
            let s = try str().trimmingCharacters(in: .whitespacesAndNewlines)
            var probe = llm.remote; probe.baseURL = s
            if let why = RemoteDiagnostics.validate(probe) { throw bad(why) }
            llm.remote.baseURL = s
        case "llm.remote.modelName": llm.remote.modelName = try str()
        case "llm.remote.apiKey": llm.remote.apiKey = try str()
        case "llm.remote.timeoutSeconds":
            let n = try num(); guard n > 0, n <= 600 else { throw bad("0 < seconds <= 600") }
            llm.remote.timeoutSeconds = n
        case "llm.remote.serverType":
            guard let t = RemoteServerType(rawValue: try str()) else { throw bad("one of \(RemoteServerType.allCases.map(\.rawValue))") }
            llm.remote.serverType = t
        case "llm.remote.contextWindow":
            let n = try num(); guard n >= 0, n == n.rounded(), n <= Double(Int32.max) else { throw bad("whole tokens, 0 = automatic") }
            llm.remote.contextWindow = Int(n)
        case "llm.thinking":
            guard let m = ThinkingMode(rawValue: try str()) else { throw bad("one of \(ThinkingMode.allCases.map(\.rawValue))") }
            llm.thinking = m
        case "voice.voiceName":
            let s = try str()
            guard TTSManager.voiceNames.contains(s) else { throw bad("one of \(TTSManager.voiceNames)") }
            voice.voiceName = s
        case "voice.speed":
            let n = try num(); guard VoiceSettings.speedRange.contains(n) else { throw bad("0.75...1.5") }
            voice.speed = n
            speedObserver?(n)
        case "voice.eouDebounceMs":
            let n = Int(try num()); guard VoiceSettings.eouRange.contains(n) else { throw bad("150...1200") }
            voice.eouDebounceMs = n
            eouObserver?(n)
        case "voice.companionEffect": voice.companionEffect = try bool(); companionEffectObserver?(voice.companionEffect)
        case "voice.breathing": voice.breathing = try bool(); breathingObserver?(voice.breathing)
        case "face.accentHex":
            let s = try str()
            guard Self.isValidHex(s) else { throw bad("#RRGGBB") }
            face.accentHex = s.uppercased()
        case "face.transcript": face.transcript = try bool()
        case "face.metricsOverlay": face.metricsOverlay = try bool()
        case "face.idleMotion": face.idleMotion = try bool()
        case "face.orientation":
            guard let o = OrientationLock(rawValue: try str()) else { throw bad("one of \(OrientationLock.allCases.map(\.rawValue))") }
            face.orientation = o
        case "camera.mode":
            guard let m = CameraMode(rawValue: try str()) else { throw bad("one of \(CameraMode.allCases.map(\.rawValue))") }
            camera.mode = m
        case "camera.position":
            guard let p = CameraPosition(rawValue: try str()) else { throw bad("one of \(CameraPosition.allCases.map(\.rawValue))") }
            camera.position = p
        case "camera.intervalMs":
            let n = Int(try num()); guard CameraSettings.intervalRange.contains(n) else { throw bad("50...5000") }
            camera.intervalMs = n
        case "face.sleepAfterSec":
            if let s = value as? String, s.lowercased() == "off" { face.sleepAfterSec = 0 } else {
                let n = Int(try num()); guard (0...86_400).contains(n) else { throw bad("0...86400 or \"off\"") }
                face.sleepAfterSec = n
            }
        case "audio.preferredIOBufferMs":
            let n = try num(); guard (2...100).contains(n) else { throw bad("2...100") }
            audio.preferredIOBufferMs = n
        case "audio.bargeMinWords":
            let n = Int(try num()); guard (1...10).contains(n) else { throw bad("1...10") }
            audio.bargeMinWords = n
        case "audio.bargeInputFloor":
            let n = try num(); guard (0...1).contains(n) else { throw bad("0...1") }
            audio.bargeInputFloor = n
        case "audio.bargeMargin":
            let n = try num(); guard (0...1).contains(n) else { throw bad("0...1") }
            audio.bargeMargin = n
        case "audio.bargeGraceMs":
            let n = try num(); guard (0...10_000).contains(n) else { throw bad("0...10000") }
            audio.bargeGraceMs = n
        case "audio.bargeNearEndMs":
            let n = try num(); guard (50...1000).contains(n) else { throw bad("50...1000") }
            audio.bargeNearEndMs = n
        case "audio.bargeDuckGain":
            let n = try num(); guard (0...1).contains(n) else { throw bad("0...1") }
            audio.bargeDuckGain = n
        case "audio.bargeDuckHoldMs":
            let n = try num(); guard (100...10_000).contains(n) else { throw bad("100...10000") }
            audio.bargeDuckHoldMs = n
        case "debug.moodPrefill": debug.moodPrefill = try bool()
        case "debug.sleepScale":
            let n = try num(); guard (1...1000).contains(n) else { throw bad("1...1000") }
            debug.sleepScale = n
        case "memory.autoRecall": memory.autoRecall = try bool()
        case "memory.longestWaitSeconds":
            if value is NSNull || (value as? String)?.lowercased() == "auto" { memory.longestWaitSeconds = nil } else {
                let n = try num(); guard n > 0 else { throw bad("a number of seconds above 0, or \"auto\"") }
                memory.longestWaitSeconds = n
            }
        case "memory.summariseEvery":
            guard let p = RollupPeriod(rawValue: try str()) else { throw bad("\"2weeks\" or \"1month\"") }
            memory.summariseEvery = p
        case "activeModelID": activeModelID = try str()
        case "activePersonaID": activePersonaID = try str()
        case "templateOverrideID": activeTemplateOverride(try str())
        case "catalogRefresh": catalogRefresh = try bool()
        default:
            if key.hasPrefix("samplingByModelID.") {
                let id = String(key.dropFirst("samplingByModelID.".count)); guard !id.isEmpty else { throw bad("model id") }
                if value is NSNull { setSampling(nil, forModelID: id); return }
                guard let o = value as? [String: Any] else { throw bad("object or null") }
                setSampling(try (sampling(forModelID: id) ?? .voiceDefault).applying(o), forModelID: id)
            } else if key.hasPrefix("ctxByModelID.") {
                let id = String(key.dropFirst("ctxByModelID.".count)); guard !id.isEmpty else { throw bad("model id") }
                if value is NSNull { setContextParams(nil, forModelID: id); return }
                guard let o = value as? [String: Any] else { throw bad("object or null") }
                setContextParams(try (contextParams(forModelID: id) ?? ContextInitParams()).applying(o), forModelID: id)
            } else if key.hasPrefix("autoCompactByModelID.") {
                let id = String(key.dropFirst("autoCompactByModelID.".count)); guard !id.isEmpty else { throw bad("model id") }
                setAutoCompact(try bool(), forModelID: id)
            } else {
                throw SettingsError.unknownKey(key)
            }
        }
        logger.info("[settings] set key=\(key) saves=\(saveCount)")
    }

    private func activeTemplateOverride(_ id: String) { templateOverrideID = id }

    static func isValidHex(_ s: String) -> Bool {
        s.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil
    }

    /// The persisted document as JSON (what is on disk) plus store-only facts. The API key is never included.
    func json() -> [String: Any] {
        var out: [String: Any] = [:]
        if let data = try? JSONEncoder().encode(document), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { out = o }
        out["apiKeySet"] = !llm.remote.apiKey.isEmpty
        out["apiKeyError"] = keychainReadError ?? NSNull()
        out["remoteConfigProblem"] = remoteConfigProblem ?? NSNull()
        out["file"] = fileURL.lastPathComponent
        out["loadedVersion"] = loadedVersion ?? NSNull()
        out["migratedFrom"] = migratedFrom ?? NSNull()
        out["recoveredFromCorruption"] = recoveredFromCorruption
        out["loadingOverride"] = loadingOverride.map { ["modelID": $0.modelID, "value": $0.value] } ?? NSNull()
        out["recoveredOverride"] = recoveredOverride.map { ["modelID": $0.modelID, "value": $0.value] } ?? NSNull()
        out["staleSentinelAtLaunch"] = staleSentinelAtLaunch.map { ["modelID": $0.modelID, "staleLaunches": $0.staleLaunches] } ?? NSNull()
        out["saveCount"] = saveCount
        out["lastSaveError"] = lastSaveError ?? NSNull()
        return out
    }
}

extension Notification.Name {
    /// Posted after `SettingsStore.llm.mode` changed (the composed prompt's suffix depends on it).
    static let llmModeChanged = Notification.Name("volocal.llmModeChanged")
}
