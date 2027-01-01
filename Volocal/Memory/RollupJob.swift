import Foundation

private let logger = VLog.logger("idle")

/// Order 50 (4.5): the scheduled compaction of the kept history (4.3). Once a local calendar day is over its notes are folded into one day summary
/// (level 2); once a period (2 weeks or 1 month from the first saved turn) is over its notes are folded into one period summary (level 3); a day that
/// is not over is folded early, for its oldest notes, when the notes would leave the next exchange without room. It is the note job's request:
/// the same fixed prompt, the same parser and checks, the same writers and the same `c`; only the source differs. A summary is written once and never
/// rewritten, and none is ever written from another summary.
///
/// The source is the raw turns of the span when they fit `c`, otherwise the notes of the span (their sentences only). A span of notes larger than
/// `c` is cut at note boundaries into consecutive parts, each written as its own summary. Facts are not read from a summary (they are carried by
/// code, from the notes). A rejected summary is retried at a later break. The job does not look at the Auto-compact setting: the history is always
/// summarised, for every model.
@MainActor
final class RollupJob: IdleJob {
    nonisolated static let jobName = "rollup"
    let name = RollupJob.jobName
    let order = IdleWork.rollupOrder
    let usesChatModel = true

    private let store: TimelineStore
    private let writers: (String?) -> [NoteWriter]
    /// `c` of a writer's model: the note job's value.
    private let limit: (NoteWriter) async -> Int?
    private let count: (String) -> Int
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let period: () -> RollupPeriod
    /// The row of the first verbatim exchange of the prompt in use when its memory block had to cut entries for room, else nil.
    private let overflow: () -> Int64?
    /// A compaction step is due or in progress: it uses the second place first (4.5 order), so no summary job starts (as for the note job).
    private let stepPending: () async -> Bool
    private let onWritten: () -> Void

    // What the passes did, for the harness and the checks.
    /// The user's memory-writing rules that are on (4.13), given to a summary request as to a note's: `NoteWriting.build`.
    private let rules: () -> [String]
    private let onRulesUsed: (Int) -> Void
    private(set) var accepted = 0
    private(set) var rejections: [String: Int] = [:]
    private(set) var failures = 0
    /// What each writer's turn at each due came to (`plan`, `stands`, `unavailable`): why a due was or was not written, for the harness.
    private(set) var decisions: [[String: Any]] = []
    /// After a rejection (4.3: a rejected chunk is retried as smaller pieces): the most notes the next stretch from that note may take, and the notes
    /// whose own summary was rejected, which stand for themselves. Dropped with the rest of the progress.
    private var splitLimit: [String: Int] = [:]
    private var standing: Set<String> = []
    /// The stretches (level, first note, notes) refused once: the same stretch refused again is cut.
    private var refusedOnce: Set<String> = []
    private func noteKey(_ level: MemoryEntry.Level, _ n: MemoryEntry) -> String { "\(level.rawValue)/\(n.firstSeq)" }
    private static func name(_ r: Resolution) -> String { switch r { case .plan: return "plan"; case .stands: return "stands"; case .unavailable: return "unavailable" } }
    private(set) var jobs: [[String: Any]] = []

    init(store: TimelineStore, writers: @escaping (String?) -> [NoteWriter], limit: @escaping (NoteWriter) async -> Int?, count: @escaping (String) -> Int,
         now: @escaping () -> Date = { Date() }, calendar: @escaping () -> Calendar = { .current }, period: @escaping () -> RollupPeriod,
         overflow: @escaping () -> Int64? = { nil }, stepPending: @escaping () async -> Bool = { false }, onWritten: @escaping () -> Void = {},
         rules: @escaping () -> [String] = { [] }, onRulesUsed: @escaping (Int) -> Void = { _ in }) {
        self.rules = rules
        self.onRulesUsed = onRulesUsed
        self.store = store
        self.writers = writers
        self.limit = limit
        self.count = count
        self.now = now
        self.calendar = calendar
        self.period = period
        self.overflow = overflow
        self.stepPending = stepPending
        self.onWritten = onWritten
    }

    // MARK: What is due

    /// The days and periods due now, oldest first, as the planner has them: before the writers' own limits are looked at.
    private func plannedDues() async -> [RollupDue] {
        guard let entries = try? await store.entries() else { return [] }
        let first = try? await store.firstTurnDate()
        let unnoted = try? await store.firstUnnotedDate()
        return RollupPlanner.due(entries: entries, firstTurn: first ?? nil, unnotedFrom: unnoted ?? nil, now: now(), period: period(),
                                 calendar: calendar(), verbatimSeq: overflow())
    }

    /// The writers of a due: the model that answered the span writes its summary (4.3), the route of its last reply.
    private func writersOf(_ d: RollupDue) async -> [NoteWriter] {
        writers((try? await store.replyRoute(atOrBefore: d.lastSeq)) ?? nil)
    }

    /// The days and periods due now, oldest first. A due whose every note stands for its part (below) is finished and is not listed.
    func due() async -> [RollupDue] {
        var out: [RollupDue] = []
        for d in await plannedDues() {
            if let w = await writersOf(d).first, case .stands = await resolve(d, for: w) { continue }
            out.append(d)
        }
        return out
    }

    func hasWork() async -> Bool {
        if await stepPending() { return false }
        for d in await plannedDues() {
            // Only a writer that is unavailable gives way to the next one: what the first writer finds standing is finished (`run`).
            writers: for w in await writersOf(d) {
                switch await resolve(d, for: w) {
                case .plan: return true
                case .stands: break writers
                case .unavailable: continue
                }
            }
        }
        return false
    }

    /// What one summary is written from.
    struct Plan {
        var due: RollupDue
        /// The notes it covers: all of the notes left for a raw source, the first part of them for a notes source.
        var notes: [MemoryEntry]
        var raw: Bool
        var source: String
        var sourceTokens: Int
        var limit: Int
    }

    enum Resolution {
        case plan(Plan)
        /// Every note left stands for its stretch: no writer is asked and the due is finished.
        case stands
        /// No writer can take it now.
        case unavailable
    }

    /// The input of a due for one writer, cut for that writer's `c` (4.3): the raw turns of what is left when they fit `c`, otherwise the first part of
    /// its notes. A span whose only input is a single note is not summarised: that note stands for the span; the same holds for a part that is one
    /// note (a note larger than `c`, or a model whose `c` is not known yet, which starts at the smallest unit): it stands for that part and the cut
    /// goes on with the notes after it, so the due still finishes.
    private func resolve(_ d: RollupDue, for writer: NoteWriter) async -> Resolution {
        let known = await limit(writer)
        let c = known ?? 0
        // The memory-writing rules are sized for the writer that writes, beside the smallest unit a summary can fall back to: one note (4.13, 4.3). A
        // source that does not fit that writer with them gives way: the raw turns to the notes, a part of notes to fewer notes, down to one note, which stands.
        let all = rules()
        func fits(_ source: String, unit: String) async -> Bool {
            guard let cap = await writer.promptCapacity() else { return true }
            let r = await NoteWriting.build(for: writer, source: source, sourceTokens: count(source), unit: unit, rules: all, count: count).0
            return count(r.system) + count(r.user) + r.maxTokens < cap
        }
        var notes = d.notes
        while !notes.isEmpty {
            let key = noteKey(d.level, notes[0])
            if standing.contains(key) { notes.removeFirst(); continue }
            var rest = d
            rest.notes = notes
            let unit = CompactionJob.source(ofNotes: [notes[0]])
            if known != nil, splitLimit[key] == nil, let raw = await rawSource(rest, limit: c), await fits(raw.source, unit: unit) {
                return .plan(Plan(due: d, notes: notes, raw: true, source: raw.source, sourceTokens: raw.tokens, limit: c))
            }
            if notes.count == 1 { return .stands }
            var part = RollupPlanner.firstPart(of: notes, limit: c, tokens: count)
            if let m = splitLimit[key] { part = Array(part.prefix(m)) }
            while part.count > 1, !(await fits(CompactionJob.source(ofNotes: part), unit: unit)) { part.removeLast() }
            if part.count == 1 { notes.removeFirst(); continue }
            let source = CompactionJob.source(ofNotes: part)
            return .plan(Plan(due: d, notes: part, raw: false, source: source, sourceTokens: count(source), limit: c))
        }
        return .stands
    }

    /// The source of the raw turns of the span, nil when it does not fit `limit`. The rows are read page by page and the reading stops as soon as the
    /// source is over the limit, so a long period costs one page more than `c`.
    private func rawSource(_ d: RollupDue, limit: Int) async -> (source: String, tokens: Int)? {
        var rows: [TimelineTurn] = []
        var from = d.firstSeq
        while from <= d.lastSeq {
            // Every row that is not a marker is at least one token, so `limit` rows are enough to know the source is over `limit`.
            guard let page = try? await store.turns(fromSeq: from, limit: max(1, limit)), !page.isEmpty else { break }
            rows += page.filter { $0.seq <= d.lastSeq }
            from = (page.last?.seq ?? d.lastSeq) + 1
            let source = CompactionJob.source(of: CompactionJob.exchanges(rows: rows, lastFinal: true).flatMap { $0 })
            let tokens = count(source)
            if tokens > limit { return nil }
            if from > d.lastSeq || page.count < max(1, limit) { return (source, tokens) }
        }
        let source = CompactionJob.source(of: CompactionJob.exchanges(rows: rows, lastFinal: true).flatMap { $0 })
        let tokens = count(source)
        return tokens > limit ? nil : (source, tokens)
    }

    // MARK: Running

    func run(stop: IdleStop) async -> Bool {
        var worked = false
        // A due that was rejected or could not be written waits for the next break; the ones after it still run.
        var tried: Set<String> = []
        while !stop.requested {
            if await stepPending() { return worked }
            var written: (Plan, NoteOutput, NoteWriter, Double)?
            var stopped = false
            var sentSystem: String?, sentRules = 0
            findNext: for d in await plannedDues() where !tried.contains(d.key) {
                tried.insert(d.key)
                // A part is cut for the writer that writes it: when the first writer fails, the part is cut again for the next one.
                for w in await writersOf(d) {
                    let resolution = await resolve(d, for: w)
                    decisions.append(["level": d.level.rawValue, "first": d.firstSeq, "last": d.lastSeq, "writer": w.route, "resolution": Self.name(resolution)])
                    if decisions.count > 64 { decisions.removeFirst() }
                    // What the first writer finds standing is finished: only a writer that is unavailable gives way to the next one.
                    if case .stands = resolution { break }
                    guard case .plan(let p) = resolution else { continue }
                    let all = rules(), unit = CompactionJob.source(ofNotes: [p.notes[0]])
                    let t0 = IdleWork.clock()
                    let attempt = await NoteWriting.attempt([w], stop: stop, build: { await NoteWriting.build(for: $0, source: p.source, sourceTokens: p.sourceTokens, unit: unit, rules: all, count: count) },
                                                            sent: { [self] r, used in sentSystem = r.system; sentRules = used; onRulesUsed(used) })
                    failures += attempt.failures
                    if case .refused = attempt.result {
                        decisions.append(["level": d.level.rawValue, "first": d.firstSeq, "last": d.lastSeq, "writer": w.route, "resolution": "refused", "failed": attempt.failures, "unavailable": attempt.unavailable])
                        if decisions.count > 64 { decisions.removeFirst() }
                    }
                    switch attempt.result {
                    case .stopped: stopped = true; break findNext
                    case .refused: continue
                    case .written(let output, let by): written = (p, output, by, IdleWork.clock() - t0); break findNext
                    }
                }
            }
            if stopped { return worked }
            guard let (p, output, by, seconds) = written else { return worked }
            do {
                var record: [String: Any] = ["level": p.due.level.rawValue, "early": p.due.early, "input": p.raw ? "raw" : "notes", "notes": p.notes.count,
                                             "sourceTokens": p.sourceTokens, "seconds": seconds, "route": by.route,
                                             "first": p.notes.first?.firstSeq ?? 0, "last": p.notes.last?.lastSeq ?? 0, "cut": !output.finished,
                                             "part": p.notes.count < p.due.notes.count, "rulesUsed": sentRules, "system": sentSystem ?? NSNull()]
                switch CompactionJob.verdict(output, source: p.source, sourceTokens: p.sourceTokens, count: count, facts: false, names: false) {
                case .failure(let r):
                    rejections[r.rawValue, default: 0] += 1
                    record["accepted"] = false; record["rejection"] = r.rawValue
                    jobs.append(record)
                    // The same stretch refused again would be refused again: it is cut into halves, down to one note, which then stands for itself.
                    let key = noteKey(p.due.level, p.notes[0])
                    if !refusedOnce.insert("\(key)/\(p.notes.count)").inserted {
                        if p.notes.count > 1 { splitLimit[key] = (p.notes.count + 1) / 2 } else { standing.insert(key) }
                    }
                    logger.info("[rollup] rejected \(r.rawValue) level=\(p.due.level.rawValue) source_tokens=\(p.sourceTokens)")
                case .success(let parsed):
                    let first = p.notes[0], last = p.notes[p.notes.count - 1]
                    let entry = MemoryEntry(id: UUID(), level: p.due.level, startTs: first.startTs, endTs: last.endTs, firstSeq: first.firstSeq, lastSeq: last.lastSeq,
                                            text: parsed.note, model: by.modelID, sourceLevel: p.raw ? 0 : 1)
                    do {
                        _ = try await store.putEntry(entry)
                        accepted += 1
                        record["summaryTokens"] = count(parsed.note); record["accepted"] = true
                        jobs.append(record)
                        onWritten()
                        worked = true
                        tried.remove(p.due.key)   // what is left of the stretch (after a note that stands) goes on in this pass
                    } catch {
                        failures += 1
                        logger.error("[rollup] save failed: \(String(describing: error))")
                        return worked
                    }
                }
            }
        }
        return worked
    }

    func discardProgress() { splitLimit = [:]; standing = []; refusedOnce = [] }

    var json: [String: Any] {
        ["accepted": accepted, "rejections": rejections, "failures": failures, "jobs": jobs, "decisions": decisions]
    }

    /// The state the harness reads: what is due now with its input, and what the passes did.
    func state() async -> [String: Any] {
        var out = json
        let dues = await due()
        out["due"] = dues.map { ["level": $0.level.rawValue, "early": $0.early, "notes": $0.notes.count, "first": $0.firstSeq, "last": $0.lastSeq] as [String: Any] }
        out["nothingDue"] = dues.isEmpty
        return out
    }
}
