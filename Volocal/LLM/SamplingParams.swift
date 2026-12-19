import Foundation

/// Range metadata for one sampling parameter (PocketPal table; S02 builds its sliders from it).
struct ParamRange: Equatable, Sendable {
    let min: Double
    let max: Double
    let step: Double
}

/// Per-model / per-persona generation parameters (A05). Codable with every key optional so stored settings
/// survive added fields. `clamped()` always yields values llama.cpp accepts.
struct SamplingParams: Codable, Equatable, Sendable {
    var temperature: Double = 0.7
    var topK: Int = 40
    var topP: Double = 0.95
    var minP: Double = 0.05
    var typicalP: Double = 1
    var penaltyLastN: Int = 64
    var penaltyRepeat: Double = 1.0
    var penaltyFreq: Double = 0
    var penaltyPresent: Double = 0
    /// 0 = off, 1 = Mirostat, 2 = Mirostat 2.0.
    var mirostat: Int = 0
    var tau: Double = 5
    var eta: Double = 0.1
    /// -1 = random every turn; >= 0 makes a turn reproducible.
    var seed: Int = -1
    /// Reply cap. Counts only tokens AFTER `</think>`; reasoning has its own budget (`thinkBudget`).
    var maxTokens: Int = 256
    /// Reasoning tokens allowed before an unterminated think block is force-closed.
    var thinkBudget: Int = 512
    var stop: [String] = []

    init() {}

    /// Defaults for spoken replies: short and warm.
    static let voiceDefault: SamplingParams = {
        var p = SamplingParams()
        p.temperature = 0.7
        p.maxTokens = 160
        return p
    }()

    static let ranges: [String: ParamRange] = [
        "temperature": ParamRange(min: 0, max: 2, step: 0.05),
        "topK": ParamRange(min: 0, max: 100, step: 1),
        "topP": ParamRange(min: 0, max: 1, step: 0.01),
        "minP": ParamRange(min: 0, max: 1, step: 0.01),
        "typicalP": ParamRange(min: 0, max: 1, step: 0.01),
        "penaltyLastN": ParamRange(min: -1, max: 2048, step: 8),
        "penaltyRepeat": ParamRange(min: 0.5, max: 2, step: 0.01),
        "penaltyFreq": ParamRange(min: -2, max: 2, step: 0.05),
        "penaltyPresent": ParamRange(min: -2, max: 2, step: 0.05),
        "mirostat": ParamRange(min: 0, max: 2, step: 1),
        "tau": ParamRange(min: 0, max: 10, step: 0.1),
        "eta": ParamRange(min: 0, max: 1, step: 0.01),
        "seed": ParamRange(min: -1, max: 2_147_483_647, step: 1),
        "maxTokens": ParamRange(min: 1, max: 2048, step: 1),
        "thinkBudget": ParamRange(min: 0, max: 2048, step: 16),
    ]

    private static func c(_ v: Double, _ key: String) -> Double {
        guard v.isFinite, let r = ranges[key] else { return ranges[key]?.min ?? 0 }
        return Swift.min(r.max, Swift.max(r.min, v))
    }
    private static func c(_ v: Int, _ key: String) -> Int { Int(c(Double(v), key)) }

    /// Values forced into their legal range (non-finite -> the range minimum, except where noted).
    func clamped() -> SamplingParams {
        var p = self
        p.temperature = Self.c(temperature, "temperature")
        p.topK = Self.c(topK, "topK")
        p.topP = Self.c(topP, "topP")
        p.minP = Self.c(minP, "minP")
        p.typicalP = Self.c(typicalP, "typicalP")
        p.penaltyLastN = Self.c(penaltyLastN, "penaltyLastN")
        p.penaltyRepeat = Self.c(penaltyRepeat, "penaltyRepeat")
        p.penaltyFreq = Self.c(penaltyFreq, "penaltyFreq")
        p.penaltyPresent = Self.c(penaltyPresent, "penaltyPresent")
        p.mirostat = Self.c(mirostat, "mirostat")
        p.tau = Self.c(tau, "tau")
        p.eta = Self.c(eta, "eta")
        p.seed = Self.c(seed, "seed")
        p.maxTokens = Self.c(maxTokens, "maxTokens")
        p.thinkBudget = Self.c(thinkBudget, "thinkBudget")
        p.stop = stop.filter { !$0.isEmpty }
        return p
    }

    /// Greedy decoding (temperature 0) and no Mirostat.
    var isGreedy: Bool { temperature <= 0 && mirostat == 0 }

    /// The sampler seed llama.cpp gets: `nil` = random (`LLAMA_DEFAULT_SEED`).
    var fixedSeed: UInt32? { seed >= 0 ? UInt32(truncatingIfNeeded: seed) : nil }

    /// Names of the stages `LlamaContext.makeSampler` builds, in order (logged as `[sampler] chain=`).
    /// A stage that would be a no-op for these values is left out, except `penalties` and the terminal one.
    var chainStages: [String] {
        let p = clamped()
        var s = ["penalties"]
        if p.mirostat == 0 {
            if p.topK > 0 { s.append("top_k") }
            if p.typicalP < 1 { s.append("typical") }
            if p.topP < 1 { s.append("top_p") }
            if p.minP > 0 { s.append("min_p") }
        }
        s.append("temp")
        switch p.mirostat {
        case 1: s.append("mirostat")
        case 2: s.append("mirostat_v2")
        default: s.append(p.temperature <= 0 ? "greedy" : "dist")
        }
        return s
    }

    var chainDescription: String { chainStages.joined(separator: ",") }

    /// Layers the model authors' recommendation (`general.sampling.*` from the GGUF, A04b) over `self`.
    func seeded(from recommended: [String: Double]) -> SamplingParams {
        var p = self
        if let v = recommended["temp"] { p.temperature = v }
        if let v = recommended["top_k"] { p.topK = Int(v) }
        if let v = recommended["top_p"] { p.topP = v }
        if let v = recommended["min_p"] { p.minP = v }
        if let v = recommended["typical_p"] { p.typicalP = v }
        if let v = recommended["penalty_repeat"] { p.penaltyRepeat = v }
        if let v = recommended["penalty_last_n"] { p.penaltyLastN = Int(v) }
        if let v = recommended["mirostat"] { p.mirostat = Int(v) }
        if let v = recommended["mirostat_tau"] { p.tau = v }
        if let v = recommended["mirostat_eta"] { p.eta = v }
        return p.clamped()
    }

    // MARK: Codable (lenient)

    private enum K: String, CodingKey {
        case temperature, topK, topP, minP, typicalP, penaltyLastN, penaltyRepeat, penaltyFreq, penaltyPresent
        case mirostat, tau, eta, seed, maxTokens, thinkBudget, stop
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let d = SamplingParams()
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? d.temperature
        topK = try c.decodeIfPresent(Int.self, forKey: .topK) ?? d.topK
        topP = try c.decodeIfPresent(Double.self, forKey: .topP) ?? d.topP
        minP = try c.decodeIfPresent(Double.self, forKey: .minP) ?? d.minP
        typicalP = try c.decodeIfPresent(Double.self, forKey: .typicalP) ?? d.typicalP
        penaltyLastN = try c.decodeIfPresent(Int.self, forKey: .penaltyLastN) ?? d.penaltyLastN
        penaltyRepeat = try c.decodeIfPresent(Double.self, forKey: .penaltyRepeat) ?? d.penaltyRepeat
        penaltyFreq = try c.decodeIfPresent(Double.self, forKey: .penaltyFreq) ?? d.penaltyFreq
        penaltyPresent = try c.decodeIfPresent(Double.self, forKey: .penaltyPresent) ?? d.penaltyPresent
        mirostat = try c.decodeIfPresent(Int.self, forKey: .mirostat) ?? d.mirostat
        tau = try c.decodeIfPresent(Double.self, forKey: .tau) ?? d.tau
        eta = try c.decodeIfPresent(Double.self, forKey: .eta) ?? d.eta
        seed = try c.decodeIfPresent(Int.self, forKey: .seed) ?? d.seed
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens) ?? d.maxTokens
        thinkBudget = try c.decodeIfPresent(Int.self, forKey: .thinkBudget) ?? d.thinkBudget
        stop = try c.decodeIfPresent([String].self, forKey: .stop) ?? d.stop
    }

    /// Harness/settings helper: applies the keys present in `json` (numbers, `stop` array) over `self`.
    /// Unknown keys throw so a typo cannot be silently ignored.
    func applying(_ json: [String: Any]) throws -> SamplingParams {
        var p = self
        func num(_ k: String, _ v: Any) throws -> Double {
            guard let n = (v as? NSNumber)?.doubleValue else { throw SamplingError.badValue(k) }
            return n
        }
        for (k, v) in json {
            switch k {
            case "temperature": p.temperature = try num(k, v)
            case "topK": p.topK = Int(try num(k, v))
            case "topP": p.topP = try num(k, v)
            case "minP": p.minP = try num(k, v)
            case "typicalP": p.typicalP = try num(k, v)
            case "penaltyLastN": p.penaltyLastN = Int(try num(k, v))
            case "penaltyRepeat": p.penaltyRepeat = try num(k, v)
            case "penaltyFreq": p.penaltyFreq = try num(k, v)
            case "penaltyPresent": p.penaltyPresent = try num(k, v)
            case "mirostat": p.mirostat = Int(try num(k, v))
            case "tau": p.tau = try num(k, v)
            case "eta": p.eta = try num(k, v)
            case "seed": p.seed = Int(try num(k, v))
            case "maxTokens": p.maxTokens = Int(try num(k, v))
            case "thinkBudget": p.thinkBudget = Int(try num(k, v))
            case "stop":
                guard let a = v as? [String] else { throw SamplingError.badValue(k) }
                p.stop = a
            default: throw SamplingError.unknownKey(k)
            }
        }
        return p.clamped()
    }

    /// JSON-friendly dump (state / harness).
    var json: [String: Any] {
        ["temperature": temperature, "topK": topK, "topP": topP, "minP": minP, "typicalP": typicalP,
         "penaltyLastN": penaltyLastN, "penaltyRepeat": penaltyRepeat, "penaltyFreq": penaltyFreq,
         "penaltyPresent": penaltyPresent, "mirostat": mirostat, "tau": tau, "eta": eta, "seed": seed,
         "maxTokens": maxTokens, "thinkBudget": thinkBudget, "stop": stop, "chain": chainDescription]
    }
}

enum SamplingError: LocalizedError {
    case unknownKey(String)
    case badValue(String)
    var errorDescription: String? {
        switch self {
        case .unknownKey(let k): return "unknown sampling key \(k)"
        case .badValue(let k): return "bad value for \(k)"
        }
    }
}

/// Per-turn token accounting for the reply cap and the think budget (A05). `maxAnswer` counts only tokens
/// outside a think block; an unterminated block is force-closed once after `thinkBudget` reasoning tokens.
struct ReplyBudget: Equatable, Sendable {
    enum Action: Equatable, Sendable { case none, forceClose, stop }

    let maxAnswer: Int
    let thinkBudget: Int
    private(set) var answer = 0
    private(set) var think = 0
    private(set) var forced = false

    init(maxAnswer: Int, thinkBudget: Int) {
        self.maxAnswer = maxAnswer
        self.thinkBudget = thinkBudget
    }

    /// Records one generated token (`insideThink` = the think filter is inside a block after this token).
    mutating func record(insideThink: Bool) -> Action {
        if insideThink {
            think += 1
            if think >= thinkBudget, !forced { forced = true; return .forceClose }
            return .none
        }
        answer += 1
        return answer >= maxAnswer ? .stop : .none
    }

    /// Total decode cap the context needs: every answer token plus the reasoning allowance.
    var contextCap: Int { maxAnswer + thinkBudget }
}
