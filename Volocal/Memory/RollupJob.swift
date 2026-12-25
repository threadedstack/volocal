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

    /// The days and periods due now, oldest first.
    func due() async -> [RollupDue] {
        guard let entries = try? await store.entries() else { return [] }
        let first = try? await store.firstTurnDate()
        let unnoted = try? await store.firstUnnotedDate()
        return RollupPlanner.due(entries: entries, firstTurn: first ?? nil, unnotedFrom: unnoted ?? nil, now: now(), period: period(),
                                 calendar: calendar(), verbatimSeq: overflow())
    }

    func hasWork() async -> Bool {
        if await stepPending() { return false }
        for d in await due() { if await plan(d) != nil { return true } }
        return false
    }

    /// What one summary is written from.
    struct Plan {
        var due: RollupDue
        /// The notes it covers: all of the due's notes for a raw source, the first part of them for a notes source.
        var notes: [MemoryEntry]
        var raw: Bool
        var source: String
        var sourceTokens: Int
        var limit: Int
        var writers: [NoteWriter]
    }

    /// The input of a due: the raw turns of the span when they fit `c`, otherwise the first part of its notes. nil when no writer can take it (no
    /// model ready, or `c` of the model not known yet).
    private func plan(_ d: RollupDue) async -> Plan? {
        // The model that answered the span writes its summary (4.3): the route of its last reply.
        let route = (try? await store.replyRoute(atOrBefore: d.lastSeq)) ?? nil
        let ws = writers(route)
        // The writer is sized as the note job sizes it (`c` of the first writer); a model whose `c` is not known yet starts at the smallest unit (4.3):
        // no raw turns, one note.
        guard let probe = ws.first else { return nil }
        let known = await limit(probe)
        let c = known ?? 0
        // The rules are sized beside the smallest unit a summary can fall back to: one note (a part is never fewer than one, 4.3). A source that does not
        // fit the first writer with them is cut shorter: the raw turns give way to the notes, and a part of notes to fewer notes, down to one.
        let unit = CompactionJob.source(ofNotes: [d.notes[0]])
        let all = rules()
        func fits(_ source: String) async -> Bool {
            guard let cap = await probe.promptCapacity() else { return true }
            let r = await NoteWriting.build(for: probe, source: source, sourceTokens: count(source), unit: unit, rules: all, count: count).0
            return count(r.system) + count(r.user) + r.maxTokens < cap
        }
        if known != nil, let raw = await rawSource(d, limit: c), await fits(raw.source) {
            return Plan(due: d, notes: d.notes, raw: true, source: raw.source, sourceTokens: raw.tokens, limit: c, writers: ws)
        }
        // A span whose only input is a single note is not summarised: that note stands for the span (4.3).
        if d.notes.count == 1 { return nil }
        var part = RollupPlanner.firstPart(of: d.notes, limit: c, tokens: count)
        while part.count > 1, !(await fits(CompactionJob.source(ofNotes: part))) { part.removeLast() }
        let source = CompactionJob.source(ofNotes: part)
        return Plan(due: d, notes: part, raw: false, source: source, sourceTokens: count(source), limit: c, writers: ws)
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
            var next: Plan?
            for d in await due() where !tried.contains(d.key) {
                if let p = await plan(d) { next = p; break }
                tried.insert(d.key)
            }
            guard let p = next else { return worked }
            tried.insert(p.due.key)
            let all = rules(), unit = CompactionJob.source(ofNotes: [p.due.notes[0]])
            var sentSystem: String?, sentRules = 0
            let t0 = IdleWork.clock()
            let attempt = await NoteWriting.attempt(p.writers, stop: stop, build: { await NoteWriting.build(for: $0, source: p.source, sourceTokens: p.sourceTokens, unit: unit, rules: all, count: count) },
                                                    sent: { [self] r, used in sentSystem = r.system; sentRules = used; onRulesUsed(used) })
            failures += attempt.failures
            switch attempt.result {
            case .stopped: return worked
            case .refused: continue
            case .written(let output, let by):
                var record: [String: Any] = ["level": p.due.level.rawValue, "early": p.due.early, "input": p.raw ? "raw" : "notes", "notes": p.notes.count,
                                             "sourceTokens": p.sourceTokens, "seconds": IdleWork.clock() - t0, "route": by.route,
                                             "first": p.notes.first?.firstSeq ?? 0, "last": p.notes.last?.lastSeq ?? 0, "cut": !output.finished,
                                             "part": p.notes.count < p.due.notes.count, "rulesUsed": sentRules, "system": sentSystem ?? NSNull()]
                switch CompactionJob.verdict(output, source: p.source, sourceTokens: p.sourceTokens, count: count, facts: false) {
                case .failure(let r):
                    rejections[r.rawValue, default: 0] += 1
                    record["accepted"] = false; record["rejection"] = r.rawValue
                    jobs.append(record)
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

    func discardProgress() {}

    var json: [String: Any] {
        ["accepted": accepted, "rejections": rejections, "failures": failures, "jobs": jobs]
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
