import Foundation

// Turn flow (docs/ai/conversation-feel-plan.md, L4): the wait between the end of the user's words and the first spoken word of the
// reply is measured, predicted from the recent turns, and filled with a short cached acknowledgement when it is long enough.
// Nothing here changes what the model reads: only when work happens and what the speaker plays before the reply.

/// Running median of the recent turns' first-token latency (ms from the end of the utterance to the first token the model made).
struct LatencyPredictor: Equatable {
    /// How many recent turns the median covers.
    static let window = 5
    private(set) var samples: [Double] = []

    mutating func add(_ ms: Double) {
        guard ms.isFinite, ms >= 0 else { return }
        samples.append(ms)
        if samples.count > Self.window { samples.removeFirst(samples.count - Self.window) }
    }

    mutating func replace(with values: [Double]) {
        samples = []
        for v in values { add(v) }
    }

    /// Median of the samples; nil before the first measured turn.
    var median: Double? {
        guard !samples.isEmpty else { return nil }
        let s = samples.sorted(), n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// The wait still ahead (ms) `elapsedMs` after the utterance ended; nil with no measurement.
    func predictedWait(elapsedMs: Double) -> Double? { median.map { max(0, $0 - elapsedMs) } }
}

/// The form of what the user said (the same three the face's thinking expressions are chosen from, plan L3).
enum BackchannelForm: String, CaseIterable, Sendable {
    case question, request, statement

    private static let questionWords: Set<String> = ["what", "whats", "why", "how", "hows", "when", "where", "who", "whom", "whose", "which",
                                                      "is", "are", "was", "were", "do", "does", "did", "can", "could", "would", "will",
                                                      "should", "shall", "have", "has", "had", "am", "isn't", "aren't", "doesn't", "don't"]
    private static let requestStarts: [String] = ["please", "can you", "could you", "would you", "will you", "tell", "show", "give", "make", "write",
                                                   "find", "look", "help", "explain", "describe", "list", "read", "play", "set", "open", "remind",
                                                   "remember", "calculate", "search", "check", "let's", "lets", "turn", "start", "stop", "say", "teach"]

    static func classify(_ text: String) -> BackchannelForm {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = t.split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        guard let first = words.first else { return .statement }
        let lead = words.prefix(2).joined(separator: " ")
        if requestStarts.contains(where: { $0 == first || $0 == lead }) { return .request }
        if t.hasSuffix("?") || questionWords.contains(first) { return .question }
        return .statement
    }

    /// The acknowledgements for this form: at least two, so one is always left when the last spoken is left out.
    var phrases: [String] {
        switch self {
        case .question: return ["Good question.", "Let me think."]
        case .request: return ["One moment.", "Mm-hm."]
        case .statement: return ["Mm-hm.", "Let me think."]
        }
    }

    static var allPhrases: [String] {
        var seen = Set<String>(), out: [String] = []
        for f in allCases { for p in f.phrases where seen.insert(p).inserted { out.append(p) } }
        return out
    }
}

/// Picks the acknowledgement of a turn: of its form's phrases, one that is shorter than the predicted wait and is not the one spoken last.
struct BackchannelChooser: Equatable {
    private(set) var last: String?

    enum Skip: String, Sendable { case noPrediction = "no-prediction", tooShortWait = "wait-not-longer-than-phrase", notRendered = "not-rendered" }

    /// `durations`: phrase -> seconds it plays for (only rendered phrases). `pick` chooses among n eligible phrases (index in 0..<n).
    func eligible(form: BackchannelForm, predictedMs: Double, durations: [String: Double]) -> [String] {
        form.phrases.filter { p in
            guard p != last, let d = durations[p] else { return false }
            return predictedMs > d * 1000
        }
    }

    mutating func choose(form: BackchannelForm, predictedMs: Double?, durations: [String: Double], pick: (Int) -> Int) -> (phrase: String?, skip: Skip?) {
        guard let predictedMs else { return (nil, .noPrediction) }
        let candidates = eligible(form: form, predictedMs: predictedMs, durations: durations)
        guard !candidates.isEmpty else {
            let rendered = form.phrases.contains { durations[$0] != nil }
            return (nil, rendered ? .tooShortWait : .notRendered)
        }
        let phrase = candidates[min(max(pick(candidates.count), 0), candidates.count - 1)]
        last = phrase
        return (phrase, nil)
    }

    mutating func reset() { last = nil }
}

/// What a rendered acknowledgement was made with. Another voice, another effect setting or another synthesis model is another file.
struct BackchannelKey: Hashable, Sendable {
    var voice: String
    var effect: Bool
    var breathing: Bool
    var model: String
    var phrase: String

    /// The file name on disk: readable settings, then a stable hash of the phrase (never `hashValue`, which changes per launch).
    var fileName: String {
        func clean(_ s: String) -> String { String(s.map { $0.isLetter || $0.isNumber ? $0 : "_" }) }
        return "\(clean(voice))-fx\(effect ? 1 : 0)b\(breathing ? 1 : 0)-\(clean(model.isEmpty ? "none" : model))-\(Self.fnv(phrase)).f32"
    }

    static func fnv(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}

/// The rendered acknowledgements on disk (Caches) and in memory. Samples are raw 32-bit floats at the speech rate.
final class BackchannelCache {
    let directory: URL
    private var memory: [BackchannelKey: [Float]] = [:]

    init(directory: URL = BackchannelCache.defaultDirectory) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static var defaultDirectory: URL {
        (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory).appendingPathComponent("Backchannels", isDirectory: true)
    }

    func samples(for key: BackchannelKey) -> [Float]? {
        if let m = memory[key] { return m }
        let url = directory.appendingPathComponent(key.fileName)
        guard let data = try? Data(contentsOf: url), data.count >= 4, data.count % 4 == 0 else { return nil }
        let out = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        memory[key] = out
        return out
    }

    func store(_ samples: [Float], for key: BackchannelKey) {
        guard !samples.isEmpty else { return }
        memory[key] = samples
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try? data.write(to: directory.appendingPathComponent(key.fileName), options: .atomic)
    }

    func has(_ key: BackchannelKey) -> Bool { samples(for: key) != nil }
}

/// One turn's measured times, all in monotonic milliseconds (`FileLogSink.monotonicMs()` clock); stage columns are relative to the end of the utterance.
struct TurnLatency: Sendable {
    var turn = 0
    var text = ""
    var endAt: Double = 0            // the recogniser decided the utterance ended
    var finalAt: Double?             // the final transcript reached the pipeline
    var prefillDoneAt: Double?       // the model finished reading the prompt
    var firstTokenAt: Double?        // the model's first token
    var firstAudioAt: Double?        // the reply's first audio was scheduled on the player
    var speechStartAt: Double?       // the reply's first audio started to sound
    var route = "local"
    var partialPrefill = false       // a prefill on the settled partial transcript ran for this turn
    // The acknowledgement.
    var predictedWaitMs: Double?
    var backchannel: String?
    var backchannelMs: Double?       // its playing time
    var backchannelSkip: String?
    var backchannelBeganAt: Double?
    var backchannelAudibleAt: Double?
    var backchannelPlayedBackAt: Double?

    var report: [String: Any] {
        func v(_ x: Double?) -> Any { x.map { ($0 * 10).rounded() / 10 } ?? NSNull() }
        let backchannel: Any = self.backchannel ?? NSNull(), skip: Any = backchannelSkip ?? NSNull()
        return ["turn": turn, "text": text, "route": route, "partialPrefill": partialPrefill,
                "stagesMs": ["finalTranscript": v(finalAt.map { $0 - endAt }), "prefillDone": v(prefillDoneAt.map { $0 - endAt }),
                             "firstToken": v(firstTokenAt.map { $0 - endAt }), "firstAudio": v(firstAudioAt.map { $0 - endAt }),
                             "speechStart": v(speechStartAt.map { $0 - endAt })],
                "firstTokenAfterFinalMs": v(firstTokenAt.flatMap { t in finalAt.map { t - $0 } }),
                "predictedWaitMs": v(predictedWaitMs), "backchannel": backchannel,
                "backchannelMs": v(backchannelMs), "backchannelSkip": skip,
                "backchannelBeganMs": v(backchannelBeganAt.map { $0 - endAt }), "backchannelAudibleMs": v(backchannelAudibleAt.map { $0 - endAt }),
                "backchannelPlayedBackMs": v(backchannelPlayedBackAt.map { $0 - endAt })]
    }
}
