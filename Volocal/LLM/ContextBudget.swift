import Foundation

/// The one budget of the whole prompt (context plan 4.1), as arithmetic on measured counts. Every term is a measurement of
/// the loaded model's prompt or a setting the user owns; nothing here is typed in and nothing limits what the model sees.
///
/// ```
/// H    = n - sys - rul - tools - mem - rec - R - T      history room: everything left of the window
/// free = H - h                                          the cells left after the history in use
/// ```
struct ContextBudget: Equatable, Sendable {
    /// The window: the loaded context (`LocalLlamaProvider.contextTokens`), before a load `ModelFit.plannedContext`, on the remote
    /// path the remote window (`RemoteWindow`).
    var window: Int
    /// The system block: persona and mood instruction, tokenised.
    var system = 0
    /// The user's always-rules block (R01a); zero until rules exist.
    var rules = 0
    /// The tool block of the model family's own format (or the remote `tools` array).
    var tools = 0
    /// The memory block (C04); zero until it exists.
    var memory = 0
    /// The per-turn blocks: the recall block and the injected topic rules (T03, R01b); zero until they exist.
    var recall = 0
    /// The reply reserve: the user's `maxTokens`, plus the user's `thinkBudget` when thinking is on.
    var reply = 0
    /// Role markers, the empty-think block, the mood prefill: the rendered prompt's tokens minus its parts.
    var template = 0
    /// The tokens of the exchanges in the window (images at their measured cost, tool steps as rendered).
    var history = 0
    /// The tokens of the newest user message (already inside `history`; shown on its own).
    var incoming = 0
    /// Of the always-rules that are on, how many the prompt carries (the first ones, whole) and how many there are.
    var rulesUsed = 0
    var rulesTotal = 0

    /// What the terms leave of the window before the history, below zero when they do not fit together (the system block with the
    /// always-rules, the tools, the reply reserve and the template are then more than the window).
    var roomBeforeHistory: Int { window - system - rules - tools - memory - recall - reply - template }
    /// H: what is left of the window for history. Never below zero.
    var historyRoom: Int { max(0, roomBeforeHistory) }
    /// The terms fit the window: the always-rules and the rest of the system block are not cut for lack of room.
    var termsFit: Bool { roomBeforeHistory >= 0 }
    /// The cells left after the history in use; negative when the history in use is larger than the room.
    var free: Int { historyRoom - history }

    /// R: the user's reply setting plus the thinking allowance when thinking is on.
    static func replyReserve(_ params: SamplingParams, thinking: ThinkingMode) -> Int {
        params.maxTokens + (thinking == .on ? params.thinkBudget : 0)
    }

    /// The read-only line of the Brain tab.
    var line: String {
        "n \(window), sys \(system), rules \(rules), tools \(tools), mem \(memory), rec \(recall), R \(reply), T \(template): H \(historyRoom), h \(history), free \(free)"
    }

    var json: [String: Any] {
        ["n": window, "sys": system, "rul": rules, "tools": tools, "mem": memory, "rec": recall, "R": reply, "T": template,
         "H": historyRoom, "fits": termsFit, "rulesUsed": rulesUsed, "rulesTotal": rulesTotal, "h": history, "u": incoming, "free": free, "line": line]
    }

    // MARK: Message token counts

    /// The tokens of each message as the window sees them: the cached count when the message carries one counted by this
    /// `tokenizer`, otherwise counted now; images at their measured cost. Only text without a count is tokenised.
    /// `counted` is called with the index and text tokens of each message tokenised now, so the caller can keep the count.
    static func messageTokens(_ messages: [ChatMessage], tokenizer: String?, imageTokens: (ChatMessage) -> Int,
                              count: (String) async -> Int, counted: ((Int, Int) -> Void)? = nil) async -> [Int] {
        var out: [Int] = []
        out.reserveCapacity(messages.count)
        for (i, m) in messages.enumerated() {
            let text: Int
            if let t = m.tokens, let id = tokenizer, m.tokenizer == id { text = t } else { text = await count(m.content); counted?(i, text) }
            out.append(text + imageTokens(m))
        }
        return out
    }

    /// A count when no tokenizer is loaded: the measured characters per token of the rows that have counts, else UTF-8 bytes
    /// (a token is at least one byte, so this never counts fewer than the real number).
    static func estimate(_ text: String, charsPerToken ratio: Double?) -> Int {
        guard !text.isEmpty else { return 0 }
        guard let ratio, ratio > 0 else { return text.utf8.count }
        return Int((Double(text.count) / ratio).rounded(.up))
    }

    /// Characters per token over the messages that have a count; nil when none has.
    static func charsPerToken(_ messages: [ConversationMessage]) -> Double? {
        var chars = 0, tokens = 0
        for m in messages { if let t = m.tokens, t > 0 { chars += (m.rawText ?? m.text).count; tokens += t } }
        return tokens > 0 ? Double(chars) / Double(tokens) : nil
    }
}

/// Where a window size came from, in the order of 4.1.
enum WindowSource: String, Sendable {
    /// What the server reports for the model.
    case server
    /// The value the user entered for the endpoint.
    case user
    /// The loaded local model's `n`.
    case local
    /// `ModelFit.plannedContext` of the active model (no local model is loaded).
    case planned
}

struct ResolvedWindow: Equatable, Sendable {
    var tokens: Int
    var source: WindowSource
}

/// The window of the remote conversation (4.1): what the server reports, else the user's value for the endpoint, else the loaded
/// local model's `n`, else `ModelFit.plannedContext`. The last two are not defaults: the remote path always has the local fallback,
/// so what it sends must fit the local context anyway.
enum RemoteWindow {
    static func resolve(reported: Int?, user: Int, local: Int?, planned: Int) -> ResolvedWindow {
        if let r = reported, r > 0 { return ResolvedWindow(tokens: r, source: .server) }
        if user > 0 { return ResolvedWindow(tokens: user, source: .user) }
        if let l = local, l > 0 { return ResolvedWindow(tokens: l, source: .local) }
        return ResolvedWindow(tokens: planned, source: .planned)
    }

    // MARK: What the servers report

    private static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.intValue > 0 else { return nil }
        return n.intValue
    }

    /// llama.cpp `/props`: the context of ONE slot, which is what a conversation gets. Verified on the Mac's llama-server (build 13368,
    /// `-c 8192 --parallel 2`): `default_generation_settings.n_ctx` = 4096 and `total_slots` = 2. A server that only reports a
    /// top-level `n_ctx` is read as the total across `total_slots`.
    static func parseProps(_ body: [String: Any]) -> Int? {
        if let d = body["default_generation_settings"] as? [String: Any], let n = int(d["n_ctx"]) { return n }
        guard let total = int(body["n_ctx"]) else { return nil }
        return total / max(1, int(body["total_slots"]) ?? 1)
    }

    /// `/v1/models` (llama.cpp): `meta.n_ctx` of the entry for `model`, or of the only entry. Read after `/props`: the same build
    /// reports 4096 here too, but other builds report the context across all slots, which no single conversation gets.
    static func parseModels(_ models: [RemoteModelInfo], model: String) -> Int? {
        if let m = models.first(where: { $0.id == model }) { return m.nCtx }
        return models.count == 1 ? models[0].nCtx : nil
    }

    /// Ollama `/api/show`: `model_info["<architecture>.context_length"]`.
    static func parseOllamaShow(_ body: [String: Any]) -> Int? {
        guard let info = body["model_info"] as? [String: Any] else { return nil }
        if let arch = info["general.architecture"] as? String, let n = int(info["\(arch).context_length"]) { return n }
        return info.first(where: { $0.key.hasSuffix(".context_length") }).flatMap { int($0.value) }
    }

    /// LM Studio `/api/v0/models/<id>`: the loaded context, else the model's maximum.
    static func parseLMStudio(_ body: [String: Any]) -> Int? {
        int(body["loaded_context_length"]) ?? int(body["max_context_length"])
    }

    /// Asks the server: `/props` (per-slot), `/v1/models`, Ollama, LM Studio. nil when no endpoint answers with a size.
    static func fetch(config cfg: RemoteServerConfig) async -> Int? {
        let timeout = cfg.timeoutSeconds   // the endpoint's own setting
        guard RemoteDiagnostics.validate(cfg) == nil, (try? NetworkGate.allow(.remote)) != nil,
              let root = RemoteOpenAIProvider.serverRoot(base: cfg.baseURL) else { return nil }
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        func get(_ path: String, post: [String: Any]? = nil) async -> [String: Any]? {
            guard let url = URL(string: root + path) else { return nil }
            var req = URLRequest(url: url)
            if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
            if let post {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: post)
            }
            guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        if let b = await get("/props"), let n = parseProps(b) { return n }
        if let models = try? await RemoteDiagnostics.listModels(config: cfg, timeout: timeout), let n = parseModels(models, model: cfg.modelName) { return n }
        if let b = await get("/api/show", post: ["model": cfg.modelName]), let n = parseOllamaShow(b) { return n }
        if let id = cfg.modelName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let b = await get("/api/v0/models/" + id), let n = parseLMStudio(b) { return n }
        return nil
    }
}

// MARK: - The compaction step (context plan 4.4)

/// How the next prompt gets its cells, per 4.4. The mechanism of a model is what C01 proved on it (`ContextCalibration`).
enum StepPath: String, Equatable, Sendable {
    /// Mechanism 1: sequence 0 is changed in place (`seq_rm`, position shift, the new notes read into the gap). `B` is 0.
    case inPlace
    /// Mechanism 2: a second sequence in the unified buffer, built in the cells the live prompt leaves free.
    case sharedCells
    /// Mechanism 3: a second `llama_context` on the same weights sized to the build.
    case secondContext
    /// The remote request: nothing is rebuilt locally, `B` is 0 and every covered exchange leaves at a step.
    case remote

    init(_ mechanism: BuildMechanism) {
        switch mechanism {
        case .inPlace: self = .inPlace
        case .sharedCells: self = .sharedCells
        case .secondContext: self = .secondContext
        }
    }
}

/// The measured quantities the trigger uses: `e` the mean size of the exchanges now in the window, `v` the loaded model's measured
/// prefill speed and `b` the measured break time per exchange of this conversation.
struct StepMeasurements: Equatable, Sendable {
    var exchange: Double
    var readSpeed: Double
    var breakSeconds: Double
    /// `v·b`: the tokens the breaks of one exchange can read.
    var readPerBreak: Double { readSpeed * breakSeconds }
}

/// The step arithmetic of 4.4, over measured counts. Nothing here is typed in: every argument is a measurement or a count.
enum CompactionStep {
    /// `k`, the smallest integer with `k ≥ (B + k·e) / (v·b)`: the exchanges that land while the build and its catch-up are read.
    /// `⌈B / (v·b − e)⌉` when `v·b > e`; nil when the breaks give less reading than the conversation adds (no solution).
    static func k(build B: Int, exchange e: Double, readPerBreak vb: Double) -> Int? {
        guard vb > e, e > 0 else { return nil }
        return max(1, Int((Double(B) / (vb - e)).rounded(.up)))
    }

    /// The `free` below which a step is due. In place and remote: `e` (`B` is 0). Shared cells: `B + 2·k·e` (the `k` landing exchanges
    /// occupy cells once in the live sequence and once in the build, and `B` is what the build holds before them). Second context: the
    /// build context holds `B + k·e` and sequence 0 only needs the `k·e` landing exchanges. With no `k` (`v·b ≤ e`) the build is read
    /// in the breaks it gets: the latest the build fits (`B`, shared cells), or one exchange of room (second context).
    static func threshold(path: StepPath, build B: Int, _ m: StepMeasurements) -> Double {
        switch path {
        case .inPlace, .remote: return m.exchange
        case .sharedCells:
            guard let k = k(build: B, exchange: m.exchange, readPerBreak: m.readPerBreak) else { return Double(B) }
            return Double(B) + 2 * Double(k) * m.exchange
        case .secondContext:
            guard let k = k(build: B, exchange: m.exchange, readPerBreak: m.readPerBreak) else { return m.exchange }
            return Double(k) * m.exchange
        }
    }

    /// What a step does at this moment.
    struct Plan: Equatable, Sendable {
        var due: Bool
        /// How many of the oldest exchanges leave the prompt (notes of the covered ones join the memory block).
        var leaving: Int
        /// `B`: the measured size of the next prompt (0 in place and remote).
        var build: Int
        var k: Int?
        /// The `free` the step is due below.
        var threshold: Double
        /// Cells the build holds (second context: `B + k·e`, or `B + e` with no `k`); 0 for the other paths.
        var cells = 0
        /// False when a limit on the second context's cells was given and even the newest exchange alone does not fit it.
        var fits = true
    }

    /// `free` = `H − h`; `fixed` = sys + rul + tools + T + the memory block as it is now; `exchanges` the tokens of each whole exchange in
    /// the window, oldest first; `notes` the tokens of the note of each exchange a note covers, oldest first (the covered ones are the
    /// oldest, so `notes.count` is how many are covered; empty with Auto-compact off or notes behind).
    ///
    /// - No rebuild (in place, remote): in place only the fewest oldest whole exchanges that give `free ≥ e` leave; on the remote path
    ///   every covered exchange leaves (the prefix changes once per step). Due when `free < e`.
    /// - Rebuild (shared cells, second context): every covered exchange leaves and the tail is the exchanges no note covers, never less
    ///   than the newest. With none covered the tail is the largest run of newest whole exchanges `t` with `free ≥ threshold(B(t))`,
    ///   and the step is due when the build that keeps everything no longer fits.
    static func plan(path: StepPath, free: Int, fixed: Int, exchanges: [Int], notes: [Int], _ m: StepMeasurements, cellLimit: Int? = nil) -> Plan {
        let count = exchanges.count
        guard count > 0 else { return Plan(due: false, leaving: 0, build: 0, k: nil, threshold: m.exchange) }
        let covered = min(notes.count, count - 1)
        switch path {
        case .remote:
            return Plan(due: Double(free) < m.exchange, leaving: covered, build: 0, k: nil, threshold: m.exchange)
        case .inPlace:
            guard Double(free) < m.exchange else { return Plan(due: false, leaving: 0, build: 0, k: nil, threshold: m.exchange) }
            var leaving = 0, got = Double(free)
            while leaving < count - 1, got < m.exchange { got += Double(exchanges[leaving]); leaving += 1 }
            return Plan(due: true, leaving: leaving, build: 0, k: nil, threshold: m.exchange)
        case .sharedCells, .secondContext:
            func build(leaving: Int) -> Int {
                fixed + notes.prefix(leaving).reduce(0, +) + exchanges[leaving...].reduce(0, +)
            }
            func step(leaving: Int) -> Plan {
                let B = build(leaving: leaving)
                let t = threshold(path: path, build: B, m)
                let k = k(build: B, exchange: m.exchange, readPerBreak: m.readPerBreak)
                let cells = path == .secondContext ? B + Int((k.map { Double($0) * m.exchange } ?? m.exchange).rounded(.up)) : 0
                return Plan(due: Double(free) < t, leaving: leaving, build: B, k: k, threshold: t, cells: cells, fits: cellLimit.map { cells <= $0 } ?? true)
            }
            // A second context the memory cannot hold at that size holds a shorter tail: the largest run of newest exchanges that fits it.
            func shrunk(_ p: Plan) -> Plan {
                guard path == .secondContext, !p.fits else { return p }
                for l in (p.leaving + 1)..<max(count, p.leaving + 1) { let q = step(leaving: l); if q.fits { var r = q; r.due = true; return r } }
                var r = step(leaving: count - 1); r.due = true; return r
            }
            if covered > 0 { return shrunk(step(leaving: covered)) }
            let all = step(leaving: 0)
            guard all.due else { return all }
            // The build that keeps everything no longer fits: the largest run of newest exchanges whose build does.
            for leaving in 1..<count {
                let p = step(leaving: leaving)
                if !p.due { var r = p; r.due = true; return shrunk(r) }
            }
            var newest = step(leaving: count - 1)
            newest.due = true
            return newest
        }
    }
}
