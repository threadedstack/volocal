import Foundation

private let logger = VLog.logger("perception")

/// The decisions of the perception loop (spec section K): when a report is due, what makes an answer silent, which line may not be said again,
/// when the companion backs off and how the user's next words settle what it did. Pure functions over the store's acts, so each is a unit test.
enum PerceptionLoop {
    /// One report per this many seconds of quiet (the cadence posted to the training machine).
    static let tickInterval: TimeInterval = 60

    /// The loop has a report to send: perception mode is on, the remote server is configured, none is in flight, and either an event arrived
    /// or the tick interval has passed since the last report (a first report is due at once).
    static func hasWork(modeOn: Bool, remoteValid: Bool, inFlight: Bool, eventPending: Bool, now: Date, lastReport: Date?, interval: TimeInterval = tickInterval) -> Bool {
        guard modeOn, remoteValid, !inFlight else { return false }
        if eventPending { return true }
        guard let lastReport else { return true }
        return now.timeIntervalSince(lastReport) >= interval
    }

    /// A line as compared for repeats: no mood tags, lower case, single spaces.
    static func normalize(_ s: String) -> String {
        let noTags = s.replacingOccurrences(of: "\\[mood:[^\\]]*\\]", with: " ", options: .regularExpression)
        return noTags.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The lines the companion said on the day of `now` (normalized): a line equal to one of them is never said again.
    static func saidToday(_ acts: [PerceptionStore.Act], now: Date, timeZone: TimeZone = .current) -> [String] {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
        let dayStart = cal.startOfDay(for: now)
        return acts.compactMap { a in
            if case .said(let s) = a.kind, a.time >= dayStart { return normalize(s) }
            return nil
        }
    }

    static func isRepeat(_ text: String, saidToday: [String]) -> Bool {
        let n = normalize(text)
        return !n.isEmpty && saidToday.contains(n)
    }

    /// Back-off: the last two `said` acts were both ignored, and since the later one neither an addressed user turn nor a new overheard line has
    /// arrived (`releasedAt` is the time of the newest of those).
    static func suppressed(acts: [PerceptionStore.Act], releasedAt: Date?) -> Bool {
        let said = acts.filter { if case .said = $0.kind { return true } else { return false } }.sorted { $0.time < $1.time }
        guard said.count >= 2, said.suffix(2).allSatisfy({ $0.outcome == .ignored }) else { return false }
        guard let releasedAt else { return true }
        return releasedAt <= said[said.count - 1].time
    }

    /// What the user says to make it stop, as their whole utterance or its first words.
    static let stopPhrases = ["stop", "be quiet", "quiet", "shut up", "not now", "leave me alone", "stop talking"]

    static func toldToStop(_ utterance: String) -> Bool {
        let letters = utterance.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "'" ? Character($0) : " " }
        let words = String(letters).split(separator: " ").joined(separator: " ")
        return stopPhrases.contains { words == $0 || words.hasPrefix($0 + " ") }
    }

    /// What an addressed utterance makes of the acts still pending.
    static func outcome(forUtterance text: String) -> SituationReport.Act.Outcome { toldToStop(text) ? .toldToStop : .answered }
}

/// Decides, from the first tokens of an answer to a situation report, whether it is `[quiet]` or speech, holding the tokens until it is clear.
/// Mood tags in front are looked through. The answer is quiet when it starts with `[quiet]`, when the companion is backing off, or when its whole
/// text equals a line already said today (so tokens are held while the text so far is still the start of such a line).
struct ProactiveGate {
    enum Reason: String, Equatable, Sendable { case quiet, repeated, suppressed, empty, failed }
    enum Verdict: Equatable, Sendable { case undecided, speech, quiet(Reason) }

    private let said: [String]
    private let suppressed: Bool
    private(set) var verdict: Verdict = .undecided
    private var text = ""

    init(saidToday: [String], suppressed: Bool) { said = saidToday; self.suppressed = suppressed }

    /// Anything at all has been fed (even only a mood tag).
    var hasText: Bool { text.contains { !$0.isWhitespace } }

    /// The words so far: complete mood tags removed, leading space gone.
    private var words: String {
        let s = text.replacingOccurrences(of: "\\[mood:[^\\]]*\\]", with: "", options: .regularExpression)
        return String(s.drop(while: { $0.isWhitespace }))
    }

    /// The text so far is the start of a mood tag that is not closed yet.
    private static func writingTag(_ w: String) -> Bool { "[mood:".hasPrefix(w) || (w.hasPrefix("[mood:") && !w.contains("]")) }

    @discardableResult
    mutating func feed(_ token: String) -> Verdict {
        guard verdict == .undecided else { return verdict }
        text += token
        let w = words
        if w.isEmpty { return verdict }
        if w.hasPrefix(PerceptionPrompt.quiet) { verdict = .quiet(.quiet); return verdict }
        if PerceptionPrompt.quiet.hasPrefix(w) { return verdict }
        if Self.writingTag(w) { return verdict }   // a mood tag still being written
        if suppressed { verdict = .quiet(.suppressed); return verdict }
        let n = PerceptionLoop.normalize(w)
        if said.contains(where: { $0.hasPrefix(n) }) { return verdict }   // may still turn out to be a whole said line
        verdict = .speech
        return verdict
    }

    /// The answer ended (or a tool call interrupts it): whatever is still undecided is decided now.
    mutating func finish() -> Verdict {
        guard verdict == .undecided else { return verdict }
        let w = words
        if w.isEmpty {
            // Mood tags and nothing else: a silent face change. Nothing at all: nothing to say.
            verdict = text.contains(where: { !$0.isWhitespace }) ? .speech : .quiet(.empty)
        } else if PerceptionPrompt.quiet.hasPrefix(w) || Self.writingTag(w) {
            verdict = .quiet(.empty)
        } else if PerceptionLoop.isRepeat(w, saidToday: said) {
            verdict = .quiet(.repeated)
        } else {
            verdict = suppressed ? .quiet(.suppressed) : .speech
        }
        return verdict
    }
}

/// One proactive turn: the report message in the history and what became of it.
@MainActor
final class ProactiveTurn {
    enum Outcome: Equatable {
        case quiet(ProactiveGate.Reason), said(String), face(String), interrupted
        var name: String {
            switch self {
            case .quiet: return "quiet"
            case .said: return "said"
            case .face: return "face"
            case .interrupted: return "interrupted"
            }
        }
    }
    let reportID: UUID
    let reportText: String
    let saidToday: [String]
    let suppressed: Bool
    /// Speech tokens went through to the reply (a later pass can no longer make the turn quiet).
    var released = false
    /// The decision was speak: a `[quiet]` from the model is not the end (`PerceptionDecision.next`).
    var decidedSpeak = false
    /// The path the turn's answer is on.
    var path: PerceptionDecision.Path = .first {
        didSet { paths.append(path) }
    }
    /// Every path the answer has been on, in order (harness).
    private(set) var paths: [PerceptionDecision.Path] = [.first]
    /// The answer was `[quiet]` (or repeated, or backed off) before anything was spoken.
    var quiet: ProactiveGate.Reason?
    private(set) var outcome: Outcome?
    private var waiters: [CheckedContinuation<Outcome, Never>] = []

    init(reportID: UUID, reportText: String, saidToday: [String], suppressed: Bool) {
        self.reportID = reportID; self.reportText = reportText; self.saidToday = saidToday; self.suppressed = suppressed
    }
    func makeGate() -> ProactiveGate { ProactiveGate(saidToday: saidToday, suppressed: suppressed) }

    /// The model's stream for one pass of this turn: its tokens are held until the gate decides (see `ProactiveGate`); every other event passes.
    /// A pass that is only a tool call (no words before it) has nothing to decide: the calls go through and the next pass decides.
    func gated(_ upstream: AsyncThrowingStream<LLMEvent, Error>) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { c in
            let task = Task { @MainActor in
                var gate = self.makeGate()
                var held: [String] = []
                var callsOnly = false
                @MainActor func verdictReached(_ v: ProactiveGate.Verdict) -> Bool {   // true: the pass is over (quiet)
                    switch v {
                    case .undecided: return false
                    case .speech:
                        self.released = true
                        held.forEach { c.yield(.token($0)) }
                        held = []
                        return false
                    case .quiet(let reason):
                        held = []
                        if !self.released { self.quiet = reason }
                        return true
                    }
                }
                @MainActor func end() { if gate.verdict == .undecided, !callsOnly { _ = verdictReached(gate.finish()) } }
                do {
                    loop: for try await event in upstream {
                        switch event {
                        case .token(let t):
                            switch gate.verdict {
                            case .speech: c.yield(event)
                            case .quiet: break loop
                            case .undecided:
                                held.append(t)
                                if verdictReached(gate.feed(t)) { break loop }
                            }
                        case .toolCalls:
                            // The calls come after the words written before them: decide, release, then the calls.
                            if gate.verdict == .undecided {
                                if gate.hasText { if verdictReached(gate.finish()) { break loop } } else { callsOnly = true }
                            }
                            c.yield(event)
                        case .reset(.restart) where !self.released:
                            gate = self.makeGate(); held = []
                            c.yield(event)
                        default: c.yield(event)
                        }
                    }
                    end()
                    c.finish()
                } catch {
                    if !gate.hasText, !self.released { self.quiet = .failed } else { end() }
                    c.finish(throwing: error)
                }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    func settle(_ o: Outcome) {
        guard outcome == nil else { return }
        outcome = o
        waiters.forEach { $0.resume(returning: o) }
        waiters = []
    }
    func settled() async -> Outcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

/// The idle job that sends the situation reports. It runs no model on the phone: the Mac answers (`usesChatModel` is false).
@MainActor
final class PerceptionJob: IdleJob {
    let name = "perception"
    /// Before the note jobs (30) and after the compaction read (20).
    let order = 25
    let usesChatModel = false

    let store: PerceptionStore
    // The pipeline's side, set by it.
    var modeOn: () -> Bool = { SettingsStore.shared.llm.mode == .perception }
    var remoteValid: () -> Bool = { RemoteOpenAIProvider.endpoint(base: SettingsStore.shared.llm.remote.baseURL, path: "chat/completions") != nil }
    var inFlight: () -> Bool = { false }
    /// Nobody is speaking and no turn is active: a turn can start right now.
    var ready: () -> Bool = { false }
    var lastExchange: () -> Date? = { nil }
    /// Starts the proactive turn for a report; false when it could not start.
    var start: (SituationReport) -> Bool = { _ in false }
    /// Step one of the answer (`PerceptionDecision`): the plain decision request for a report; nil when none could be asked or it failed (step two
    /// then runs as if it had said speak).
    var decide: (SituationReport) async -> PerceptionDecision.Result? = { _ in nil }
    /// A camera glance, taken before each proactive turn when the senses can.
    var glance: () async -> Void = {}
    var poke: () -> Void = {}
    var clock: () -> Date = { Date() }
    var interval: TimeInterval = PerceptionLoop.tickInterval

    private(set) var eventPending = false
    /// The newest addressed user turn or new overheard line: ends a back-off.
    private(set) var releasedAt: Date?
    private(set) var reports = 0
    /// The decision step of the report being built is in flight.
    private(set) var deciding = false
    /// What an addressed turn that came while the decision was asked makes of the pending acts (they were settled for the report, which is not sent).
    private var addressedDuring: SituationReport.Act.Outcome?
    private var decision: Task<PerceptionDecision.Result?, Never>?
    /// What step one answered for the newest report (nil when it asked nothing) and what it cost.
    private(set) var lastDecision: PerceptionDecision.Result?
    /// The path that produced the reply of the newest report's turn (`first`, `retry`, `lowTemp`); nil until one did.
    var spokeVia: PerceptionDecision.Path?
    private var ticker: Task<Void, Never>?

    init(store: PerceptionStore = .shared) {
        self.store = store
        releasedAt = store.snapshot.overheard.last?.time
    }

    var suppressed: Bool { PerceptionLoop.suppressed(acts: store.snapshot.acts, releasedAt: releasedAt) }
    /// The harness `state`.
    var json: [String: Any] {
        var reason: Any = NSNull()
        if !modeOn() { reason = "not perception mode" } else if !remoteValid() { reason = "no valid remote" } else if suppressed { reason = "backing off" }
        return ["lastReport": store.snapshot.lastReport.map { $0.timeIntervalSince1970 } ?? NSNull(), "inFlight": inFlight(), "suppressed": reason,
                "eventPending": eventPending, "reports": reports, "intervalSeconds": interval,
                "spokeVia": spokeVia?.rawValue ?? NSNull(),
                "lastDecision": lastDecision.map { ["answer": $0.answer.rawValue, "ms": $0.ms, "maxTokens": $0.maxTokens, "text": $0.text] as [String: Any] } ?? NSNull()]
    }

    // MARK: Inputs

    /// A sense wrote something: a report is due.
    func eventArrived() {
        eventPending = true
        if let t = store.snapshot.overheard.last?.time, t > (releasedAt ?? .distantPast) { releasedAt = t }
        poke()
    }

    /// The user spoke to the companion (not overheard): its pending acts get their outcome.
    func userAddressed(_ text: String) {
        let outcome = PerceptionLoop.outcome(forUtterance: text)
        if deciding, addressedDuring == nil { addressedDuring = outcome }
        store.settlePendingActs(outcome)
        releasedAt = clock()
    }

    /// Wakes the scheduler when the interval since the last report has passed; follows the mode.
    func refreshTicker() {
        guard modeOn() else { ticker?.cancel(); ticker = nil; return }
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.poke()
                let due = (self.store.snapshot.lastReport ?? self.clock()).addingTimeInterval(self.interval)
                let wait = due.timeIntervalSince(self.clock())
                try? await Task.sleep(for: .seconds(wait > 0 ? wait : self.interval))
            }
        }
    }

    // MARK: IdleJob

    func hasWork() async -> Bool {
        PerceptionLoop.hasWork(modeOn: modeOn(), remoteValid: remoteValid(), inFlight: inFlight() || deciding, eventPending: eventPending, now: clock(),
                               lastReport: store.snapshot.lastReport, interval: interval)
    }

    func run(stop: IdleStop) async -> Bool {
        guard await hasWork() else { return false }
        guard ready() else { return false }
        await glance()
        guard !stop.requested else { return false }
        return await send(stop: stop) != nil
    }

    private func unsettle(_ times: [Date], addressed: SituationReport.Act.Outcome?) {
        store.unsettleActs(at: times)
        if let addressed { store.settlePendingActs(addressed) }
    }

    /// A user turn began: a decision in flight is abandoned (it never competes with a reply).
    func abandonDecision() { decision?.cancel() }

    /// Builds the report now, asks step one and then, unless it said quiet, starts the turn (the scheduler's run, and the harness
    /// `perception_tick`). A quiet decision ends the report there: it is built, nothing is spoken and no second request is sent. nil when no turn
    /// can start, or when one began while the decision was asked (the report is then not built and the acts stay as they were).
    func send(stop: IdleStop? = nil) async -> SituationReport? {
        guard ready(), !deciding else { return nil }
        let now = clock()
        // No addressed turn came since these acts (an addressed turn settles them as it arrives): they were ignored.
        let pending = store.snapshot.acts.filter { $0.outcome == .pending }.map(\.time)
        store.settlePendingActs(.ignored)
        let report = store.report(now: now, lastExchange: lastExchange())
        deciding = true
        addressedDuring = nil
        lastDecision = nil
        spokeVia = nil
        let asked = Task { @MainActor in await self.decide(report) }
        decision = asked
        stop?.onRequest { asked.cancel() }
        let result = await asked.value
        decision = nil
        deciding = false
        let during = addressedDuring
        addressedDuring = nil
        // Not sent: the acts settled for this report go back, and a user turn that addressed the companion meanwhile settles them as it would have.
        guard ready(), !asked.isCancelled, during == nil, !(stop?.requested ?? false) else { unsettle(pending, addressed: during); return nil }
        lastDecision = result
        if let result { logger.info("[perception.loop] decision \(result.answer.rawValue) ms=\(result.ms) max_tokens=\(result.maxTokens)") }
        if result?.answer != .quiet {
            guard start(report) else { unsettle(pending, addressed: during); lastDecision = nil; return nil }
        }
        store.reportBuilt(at: now)
        eventPending = false
        reports += 1
        logger.info("[perception.loop] report sent senses=\(report.senses.count) overheard=\(report.overheard.count) acts=\(report.acts.count)")
        return report
    }

    func discardProgress() {}

    /// The phone reset: what the loop remembers goes with the store.
    func reset() { eventPending = false; releasedAt = nil; reports = 0; lastDecision = nil; spokeVia = nil }
}
