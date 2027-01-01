import Foundation
import SQLite3

private let logger = VLog.logger("perception")

extension TimelineStore {
    /// The user and assistant rows saved after `since` (all of them with nil), oldest first: what happened in the conversation since the last
    /// reflection.
    func exchangeTurns(since: Date?) throws -> [TimelineTurn] {
        let s = try statement("SELECT seq, id, ts, role, text, raw, meta FROM turns WHERE ts > ? AND role IN ('user', 'assistant') ORDER BY seq")
        sqlite3_bind_double(s, 1, since?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        return try readTurns(s)
    }
}

/// The pure parts of the reflection step (spec section K): whether there is something to reflect on, what the events are, and the cut to the window.
enum ReflectionPlan {
    /// Something happened since the last reflection (a user or assistant row, an act, an overheard line) and the exchange has ended.
    @MainActor
    static func hasWork(store: PerceptionStore, turns: [TimelineTurn], exchangeEnded: Bool) -> Bool {
        guard exchangeEnded else { return false }
        let since = store.snapshot.lastReflection ?? .distantPast
        return turns.contains { $0.ts > since && ($0.role == .user || $0.role == .assistant) }
            || store.snapshot.acts.contains { $0.time > since } || store.snapshot.overheard.contains { $0.time > since }
    }

    /// The events since the last reflection in time order: the timeline's user and assistant rows, the overheard lines and the acts. An assistant
    /// row whose text equals a `said` act of the store is left out (the act covers it); each act covers one row. Nothing after `upTo` is in (it is
    /// the next reflection's, which starts there).
    @MainActor
    static func events(store: PerceptionStore, turns: [TimelineTurn], upTo: Date = .distantFuture) -> [ReflectionPrompt.Event] {
        let since = store.snapshot.lastReflection ?? .distantPast
        var said: [String] = store.snapshot.acts.compactMap { a in
            guard a.time > since, case .said(let s) = a.kind else { return nil }
            return SituationReport.oneLine(s)
        }
        var out: [ReflectionPrompt.Event] = []
        for t in turns where t.ts > since {
            let text = SituationReport.oneLine(t.text)
            guard !text.isEmpty else { continue }
            switch t.role {
            case .user: out.append(.user(t.ts, t.text))
            case .assistant:
                if let i = said.firstIndex(of: text) { said.remove(at: i); continue }
                out.append(.assistant(t.ts, t.text))
            default: continue
            }
        }
        out += store.overheardEvents(since: since)
        out += store.actEvents(since: since)
        out = out.filter { $0.time <= upTo }
        return out.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// One request after the cut: the events that are left, the messages and the bound on the reply.
    struct Fitted: Equatable {
        var events: [ReflectionPrompt.Event]
        var user: String
        var maxTokens: Int
        var dropped: Int
    }
    /// The form of an answer with nothing in it, which the reply bound allows for beside the input's size.
    static let framing = #"{"intentions": [], "facts": [], "questions_i_am_curious_about": []}"#

    /// The newest events that fit `window` with the system prompt, the memory block (never cut), the agenda and a reply of at most the input's
    /// size; the oldest events go first. nil when even no event fits.
    @MainActor
    static func fit(now: Date, memory: String, agenda: [SituationReport.AgendaItem], events: [ReflectionPrompt.Event], window: Int, timeZone: TimeZone = .current,
                    count: (String) -> Int) -> Fitted? {
        let system = count(ReflectionPrompt.systemPrompt), framing = count(Self.framing)
        func make(_ drop: Int) -> Fitted? {
            let kept = Array(events.dropFirst(drop))
            let user = ReflectionPrompt.userMessage(now: now, memory: memory, agenda: agenda, events: kept, timeZone: timeZone)
            let size = count(user), bound = size + framing
            return system + size + bound < window ? Fitted(events: kept, user: user, maxTokens: bound, dropped: drop) : nil
        }
        // The size only falls as events go, so the fewest to drop is found by bisection.
        guard make(events.count) != nil else { return nil }
        var lo = 0, hi = events.count
        while lo < hi { let mid = (lo + hi) / 2; if make(mid) != nil { hi = mid } else { lo = mid + 1 } }
        return make(lo)
    }
}

/// The reflection step in the idle scheduler (spec section K), after the note job: one plain request to the remote model with the memory, the
/// agenda and what happened since the last reflection; the answer replaces the agenda and its facts go into memory. It decodes nothing locally.
@MainActor
final class ReflectionJob: IdleJob {
    nonisolated static let jobName = "reflection"
    let name = ReflectionJob.jobName
    let order = 35
    let usesChatModel = false

    /// What one reflection did.
    struct Outcome: Equatable {
        /// The request was sent.
        var sent = false
        /// The answer parsed.
        var parsed = false
        var output: ReflectionPrompt.Output?
        var raw: String?
        /// The facts of the answer that were new in the memory.
        var factsSaved: [String] = []
        /// Why no request was sent or no answer came, when so.
        var problem: String?
        var system: String?
        var user: String?
        var dropped = 0
        var at: Date?
    }

    private let store: PerceptionStore
    private let enabled: () -> Bool
    private let config: () -> RemoteServerConfig
    private let window: () -> Int
    private let count: (String) -> Int
    private let exchangeEnded: () -> Bool
    private let memory: () async -> String
    private let turnsSince: (Date?) async -> [TimelineTurn]
    private let saveFacts: ([(text: String, sourceSeq: Int64, ts: Date)]) async throws -> [String]
    private let complete: (_ messages: [ChatMessage], _ params: SamplingParams, _ config: RemoteServerConfig) async throws -> NoteOutput
    private let now: () -> Date
    private var running = false
    private(set) var last: Outcome?
    private(set) var runs = 0

    /// `enabled`: perception mode is on. `memory`: the memory block text the remote prompt shows ("" when empty).
    init(store: PerceptionStore, enabled: @escaping () -> Bool, config: @escaping () -> RemoteServerConfig, window: @escaping () -> Int,
         count: @escaping (String) -> Int, exchangeEnded: @escaping () -> Bool, memory: @escaping () async -> String,
         turnsSince: @escaping (Date?) async -> [TimelineTurn], saveFacts: @escaping ([(text: String, sourceSeq: Int64, ts: Date)]) async throws -> [String],
         complete: @escaping (_ messages: [ChatMessage], _ params: SamplingParams, _ config: RemoteServerConfig) async throws -> NoteOutput = { m, p, c in
             try await RemoteOpenAIProvider.complete(messages: m, params: p, config: c, thinkingOff: true) },
         now: @escaping () -> Date = Date.init) {
        self.store = store; self.enabled = enabled; self.config = config; self.window = window; self.count = count
        self.exchangeEnded = exchangeEnded; self.memory = memory; self.turnsSince = turnsSince; self.saveFacts = saveFacts
        self.complete = complete; self.now = now
    }

    private func ready() -> String? {
        guard enabled() else { return "perception mode is off" }
        return RemoteDiagnostics.validate(config())
    }

    func hasWork() async -> Bool {
        guard !running, ready() == nil, exchangeEnded() else { return false }
        return ReflectionPlan.hasWork(store: store, turns: await turnsSince(store.snapshot.lastReflection), exchangeEnded: true)
    }

    func run(stop: IdleStop) async -> Bool {
        guard await hasWork() else { return false }
        let o = await reflect(stop: stop)
        return o.parsed
    }

    func discardProgress() {}

    /// One reflection now, whether or not anything happened (the harness).
    func reflect(stop: IdleStop = IdleStop()) async -> Outcome {
        var o = Outcome()
        guard !running else { o.problem = "a reflection is already running"; return o }
        if let why = ready() { o.problem = why; last = o; return o }
        running = true
        defer { running = false }
        let start = now()
        let turns = await turnsSince(store.snapshot.lastReflection)
        let events = ReflectionPlan.events(store: store, turns: turns, upTo: start)
        let memoryText = await memory()
        guard let fitted = ReflectionPlan.fit(now: start, memory: memoryText, agenda: store.agendaItems, events: events, window: window(), count: count) else {
            o.problem = "the memory and the agenda do not fit the remote window"
            logger.warning("[reflection] \(o.problem ?? "")")
            last = o; return o
        }
        o.dropped = fitted.dropped; o.system = ReflectionPrompt.systemPrompt; o.user = fitted.user
        let cfg = config()
        do { try NetworkGate.allow(.remote) } catch { o.problem = error.localizedDescription; last = o; return o }
        let messages = [ChatMessage(role: .system, content: ReflectionPrompt.systemPrompt), ChatMessage(role: .user, content: fitted.user)]
        let params = LocalNoteWriter.sampling(maxTokens: fitted.maxTokens)
        let complete = self.complete
        let task = Task.detached { () -> Result<NoteOutput, Error> in
            do { return .success(try await complete(messages, params, cfg)) } catch { return .failure(error) }
        }
        stop.onRequest { task.cancel() }
        o.sent = true; runs += 1
        let result = await task.value
        if stop.requested { o.problem = "stopped"; last = o; return o }
        switch result {
        case .failure(let e): o.problem = e.localizedDescription; logger.warning("[reflection] request failed: \(e.localizedDescription)")
        case .success(let out):
            o.raw = out.text
            guard let parsed = ReflectionPrompt.parse(out.text) else {
                o.problem = "the answer did not parse"; logger.warning("[reflection] the answer did not parse; nothing changed")
                last = o; return o
            }
            o.parsed = true; o.output = parsed
            store.reflected(parsed, at: start)
            o.at = start
            let seq = turns.map(\.seq).max() ?? 0
            do { o.factsSaved = try await saveFacts(parsed.facts.map { ($0, seq, start) }) }
            catch { o.problem = "facts not saved: \(error.localizedDescription)"; logger.error("[reflection] facts not saved: \(error.localizedDescription)") }
            logger.info("[reflection] intentions=\(parsed.intentions.count) facts=\(o.factsSaved.count)")
        }
        last = o
        return o
    }

    /// The harness `state` entry: when the step last read the store's events, what the agenda is now, and the last result.
    var json: [String: Any] {
        let agenda = store.snapshot.agenda.map { ["what": $0.what, "when": $0.when, "why": $0.why] }
        var out: [String: Any] = ["runs": runs, "agenda": agenda, "lastReflection": store.snapshot.lastReflection?.timeIntervalSince1970 ?? NSNull(), "last": NSNull()]
        if let o = last {
            out["last"] = ["sent": o.sent, "parsed": o.parsed, "problem": o.problem ?? NSNull(), "intentions": o.output?.intentions.count ?? NSNull(),
                           "facts": o.factsSaved, "dropped": o.dropped, "raw": o.raw ?? NSNull()] as [String: Any]
        }
        return out
    }
}
