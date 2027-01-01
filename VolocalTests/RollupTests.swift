import XCTest
@testable import Volocal

// target: sim (the planner is pure and the job runs over a fake writer and a temporary store: no model, audio, thermal, lock or performance dependency)
/// The scheduled compaction of context plan 4.3, 4.5: which days and periods are due, what a summary is written from, and what the prompt and search
/// do with the summaries.
@MainActor
final class RollupTests: XCTestCase {
    private var dirs: [URL] = []
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    /// 2027-01-01 00:00 UTC.
    private let base = Date(timeIntervalSince1970: 1_798_761_600)
    private let dayLength = 86_400.0

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func at(day: Double, hour: Double = 0) -> Date { base.addingTimeInterval(day * dayLength + hour * 3600) }
    private func tokens(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }

    private func note(_ first: Int64, _ last: Int64, day: Double, text: String? = nil) -> MemoryEntry {
        MemoryEntry(id: UUID(), level: .note, startTs: at(day: day, hour: 1), endTs: at(day: day, hour: 2), firstSeq: first, lastSeq: last, text: text ?? "note \(first)")
    }
    private func summary(_ level: MemoryEntry.Level, _ first: Int64, _ last: Int64, day: Double = 0, text: String = "summary") -> MemoryEntry {
        MemoryEntry(id: UUID(), level: level, startTs: at(day: day), endTs: at(day: day, hour: 3), firstSeq: first, lastSeq: last, text: text)
    }
    private func due(_ entries: [MemoryEntry], first: Date? = nil, unnoted: Date? = nil, now: Date, period: RollupPeriod = .twoWeeks, verbatim: Int64? = nil) -> [RollupDue] {
        RollupPlanner.due(entries: entries, firstTurn: first ?? at(day: 0), unnotedFrom: unnoted, now: now, period: period, calendar: utc, verbatimSeq: verbatim)
    }

    // MARK: Planner: days

    func testAFinishedDayWithNotesIsDueAndTheCurrentDayIsNot() {
        let notes = [note(1, 2, day: 0), note(3, 4, day: 0), note(5, 6, day: 1)]
        let d = due(notes, now: at(day: 1, hour: 12))
        XCTAssertEqual(d.map(\.level), [.day])
        XCTAssertEqual(d[0].notes.map(\.firstSeq), [1, 3], "the notes of the finished day, not those of the day in progress")
        XCTAssertTrue(due(notes, now: at(day: 0, hour: 23)).isEmpty, "the first day is still going")
        XCTAssertEqual(due(notes, now: at(day: 1)).count, 1, "a day is over at its last instant")
    }

    func testADayWaitsWhileATurnOfItStillHasNoNote() {
        let notes = [note(1, 2, day: 0)]
        XCTAssertTrue(due(notes, unnoted: at(day: 0, hour: 5), now: at(day: 1, hour: 1)).isEmpty)
        XCTAssertEqual(due(notes, unnoted: at(day: 1, hour: 0.5), now: at(day: 1, hour: 1)).count, 1)
    }

    func testNotesAlreadyUnderADaySummaryAreNotFoldedAgain() {
        let notes = [note(1, 2, day: 0), note(3, 4, day: 0), note(5, 6, day: 1)]
        XCTAssertEqual(due(notes + [summary(.day, 1, 4)], now: at(day: 3)).map { $0.notes.map(\.firstSeq) }, [[5]], "only day one's note remains")
        // A day folded in two parts: the later notes of the same day form their own summary.
        XCTAssertEqual(due(notes + [summary(.day, 1, 2)], now: at(day: 1, hour: 6)).first?.notes.map(\.firstSeq), [3])
    }

    func testTheEarlyFoldTakesTheCurrentDaysOldestNotesThatEndBeforeTheVerbatimExchangesAndNeedsTheBlockToBeCut() {
        let notes = [note(1, 2, day: 5), note(3, 4, day: 5), note(5, 6, day: 5), note(7, 8, day: 5)]
        let now = at(day: 5, hour: 20)
        XCTAssertTrue(due(notes, now: now, verbatim: nil).isEmpty, "a block that fits needs nothing")
        let early = due(notes, now: now, verbatim: 7)
        XCTAssertEqual(early.count, 1)
        XCTAssertTrue(early[0].early)
        XCTAssertEqual(early[0].notes.map(\.firstSeq), [1, 3, 5], "the note that reaches the verbatim rows waits: the rest of the day gets its own summary later")
        XCTAssertEqual(due(Array(notes.prefix(1)), now: now, verbatim: 7).count, 1, "the plan folds the oldest notes of the day, however many")
        // The rest, later: the first summary stands and the remaining note is the next summary of the day.
        let later = due(notes + [summary(.day, 1, 6)], now: at(day: 6), verbatim: nil)
        XCTAssertEqual(later.first?.notes.map(\.firstSeq), [7])
        XCTAssertFalse(later.first?.early ?? true)
    }

    // MARK: Planner: periods

    func testPeriodBoundariesForTwoWeeksAndOneMonthCountFromTheFirstTurn() {
        let first = at(day: 10, hour: 15)   // 2027-01-11 15:00
        XCTAssertEqual(RollupPeriod.twoWeeks.boundary(0, from: first, calendar: utc), at(day: 10))
        XCTAssertEqual(RollupPeriod.twoWeeks.boundary(1, from: first, calendar: utc), at(day: 24))
        XCTAssertEqual(RollupPeriod.twoWeeks.index(of: at(day: 24).addingTimeInterval(-1), from: first, calendar: utc), 0)
        XCTAssertEqual(RollupPeriod.twoWeeks.index(of: at(day: 24), from: first, calendar: utc), 1)
        XCTAssertEqual(RollupPeriod.twoWeeks.index(of: at(day: 24 + 14 * 3), from: first, calendar: utc), 4)
        XCTAssertEqual(RollupPeriod.month.boundary(1, from: first, calendar: utc), at(day: 41), "2027-02-11")
        XCTAssertEqual(RollupPeriod.month.index(of: at(day: 41).addingTimeInterval(-1), from: first, calendar: utc), 0)
        XCTAssertEqual(RollupPeriod.month.index(of: at(day: 41), from: first, calendar: utc), 1)
        XCTAssertEqual(RollupPeriod.month.index(of: at(day: 10 + 365), from: first, calendar: utc), 12)
    }

    func testAPeriodIsDueOnceItIsOverFromItsNotesAndNotBefore() {
        let notes = [note(1, 2, day: 0), note(3, 4, day: 13), note(5, 6, day: 14)]
        let early = due(notes, now: at(day: 13, hour: 20)).filter { $0.level == .period }
        XCTAssertTrue(early.isEmpty)
        let over = due(notes, now: at(day: 14, hour: 1)).filter { $0.level == .period }
        XCTAssertEqual(over.count, 1)
        XCTAssertEqual(over[0].notes.map(\.firstSeq), [1, 3], "the notes of the first two weeks; day 14 starts the next period")
    }

    func testChangingThePeriodAffectsOnlyPeriodsNotYetSummarised() {
        let notes = [note(1, 2, day: 0), note(3, 4, day: 13), note(5, 6, day: 20), note(7, 8, day: 40)]
        let done = [summary(.period, 1, 4, day: 0)]
        // With two weeks the next period holds day 20; with a month the same notes fall in the month the first summary partly covers.
        let weeks = due(notes + done, now: at(day: 60), period: .twoWeeks).filter { $0.level == .period }
        XCTAssertEqual(weeks.map { $0.notes.map(\.firstSeq) }, [[5], [7]])
        let month = due(notes + done, now: at(day: 60), period: .month).filter { $0.level == .period }
        XCTAssertEqual(month.map { $0.notes.map(\.firstSeq) }, [[5], [7]], "notes under the summary already written are never folded again")
        XCTAssertFalse((weeks + month).contains { $0.notes.contains { $0.firstSeq <= 4 } })
    }

    func testCatchUpAfterAnAbsenceIsOldestFirstAndADayComesBeforeThePeriodThatEndsWithIt() {
        let notes = [note(1, 2, day: 0), note(3, 4, day: 13), note(5, 6, day: 14), note(7, 8, day: 27)]
        let d = due(notes, now: at(day: 40))
        XCTAssertEqual(d.map { "\($0.level.rawValue):\($0.firstSeq)" }, ["2:1", "2:3", "3:1", "2:5", "2:7", "3:5"])
        XCTAssertEqual(d.map(\.end), d.map(\.end).sorted())
    }

    // MARK: Planner: parts

    func testPartsAreCutAtNoteBoundariesAndCoverTheSpanExactlyOnce() {
        var notes: [MemoryEntry] = []
        for i in 0..<9 { notes.append(note(Int64(i * 2 + 1), Int64(i * 2 + 2), day: 0, text: "one two three four five six seven eight")) }
        let limit = 20
        let parts = RollupPlanner.parts(of: notes, limit: limit, tokens: tokens)
        XCTAssertGreaterThan(parts.count, 1)
        let flat: [MemoryEntry] = parts.flatMap { $0 }
        XCTAssertEqual(flat.map { $0.id }, notes.map { $0.id }, "every note in exactly one part, in order")
        for p in parts { XCTAssertLessThanOrEqual(tokens(CompactionJob.source(ofNotes: p)), limit) }
        let sizes: [Int] = parts.dropLast().map { $0.count }
        XCTAssertEqual(sizes, Array(repeating: 2, count: parts.count - 1), "as many whole notes as fit")
        // A note bigger than the limit is a part of its own.
        let tiny: [[MemoryEntry]] = RollupPlanner.parts(of: Array(notes.prefix(2)), limit: 3, tokens: tokens)
        XCTAssertEqual(tiny.map { $0.count }, [1, 1])
    }

    // MARK: The job

    private final class Writer: NoteWriter {
        let route: String
        var modelID: String?
        var calibratedChunk: Int?
        var requests: [NoteRequest] = []
        var answer: (NoteRequest) -> NoteWriteResult
        init(route: String = "local", model: String? = "model.gguf", answer: @escaping (NoteRequest) -> NoteWriteResult = { _ in Writer.summary() }) {
            self.route = route; modelID = model; self.answer = answer
        }
        func write(_ r: NoteRequest, stop: IdleStop) async -> NoteWriteResult { requests.append(r); return answer(r) }
        nonisolated static func summary(_ text: String = "A short summary.", facts: [String] = []) -> NoteWriteResult {
            .written(NoteOutput(text: "NOTE: \(text)\nFACTS:\n" + (facts.isEmpty ? "- none" : facts.map { "- \($0)" }.joined(separator: "\n")), finished: true, tokens: nil))
        }
    }

    /// `days` days of `perDay` exchanges each, one note per exchange (two rows each, `words` words a row). Rows are dated inside their day.
    private func store(days: Int, perDay: Int = 3, words: Int = 8, notes: Bool = true, route: String? = nil, noteWords: [Int]? = nil) async throws -> TimelineStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("rollup-\(UUID().uuidString)")
        dirs.append(d)
        let s = TimelineStore(url: d.appendingPathComponent("timeline.sqlite"))
        try await s.open()
        var seq: Int64 = 1
        for day in 0..<days {
            for j in 0..<perDay {
                let body = (0..<words).map { "d\(day)e\(j)w\($0)" }.joined(separator: " ")
                let ts = at(day: Double(day), hour: Double(j) + 1)
                try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: ts, role: .user, text: "question \(body)"))
                var reply = TimelineTurn(seq: seq + 1, id: UUID(), ts: ts.addingTimeInterval(30), role: .assistant, text: "answer \(body)")
                reply.meta.route = route
                try await s.append(reply)
                if notes {
                    _ = try await s.putNote(MemoryEntry(id: UUID(), level: .note, startTs: ts, endTs: ts.addingTimeInterval(30), firstSeq: seq, lastSeq: seq + 1,
                                                        text: noteWords.map { w in (0..<w[j % w.count]).map { "x\(j)w\($0)" }.joined(separator: " ") } ?? "note of day \(day) exchange \(j) about \(body)"), facts: [])
                }
                seq += 2
            }
        }
        return s
    }

    private func job(_ s: TimelineStore, _ writers: [NoteWriter], c: Int? = 10_000, now: Date, period: @escaping () -> RollupPeriod = { .twoWeeks },
                     overflow: @escaping () -> Int64? = { nil }, pending: Bool = false, route: ((String?) -> Void)? = nil, written: @escaping () -> Void = {}) -> RollupJob {
        RollupJob(store: s, writers: { r in route?(r); return writers }, limit: { _ in c }, count: { [self] in tokens($0) }, now: { now }, calendar: { [self] in utc },
                  period: period, overflow: overflow, stepPending: { pending }, onWritten: written)
    }

    func testADaySummaryIsWrittenFromTheRawTurnsWhenTheyFitCAndCitesItsSpan() async throws {
        let s = try await store(days: 2)
        let w = Writer()
        var calls = 0
        let j = job(s, [w], now: at(day: 1, hour: 12), written: { calls += 1 })
        let worked = await j.run(stop: IdleStop())
        XCTAssertTrue(worked)
        XCTAssertEqual(w.requests.count, 1)
        let r = w.requests[0]
        XCTAssertEqual(r.system, CompactionJob.systemPrompt, "the note job's prompt")
        XCTAssertTrue(r.user.hasPrefix("Conversation:\nUser: question d0e0w0"), "the raw turns, as the note job reads them")
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual([e[0].firstSeq, e[0].lastSeq], [1, 6], "the span of the day's notes")
        XCTAssertEqual(e[0].startTs, at(day: 0, hour: 1)); XCTAssertEqual(e[0].endTs, at(day: 0, hour: 3).addingTimeInterval(30))
        XCTAssertEqual(e[0].sourceLevel, 0); XCTAssertEqual(e[0].model, "model.gguf")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(r.maxTokens, tokens(r.user.replacingOccurrences(of: "Conversation:\n", with: "")) + tokens(CompactionJob.framing), "limit = its source plus the output form")
    }

    func testTheInputIsTheNotesWhenTheRawTurnsDoNotFitC() async throws {
        let s = try await store(days: 2)
        let w = Writer()
        // The three notes of the day fit; their raw turns (about twice the words) do not.
        let notesOnly = try await s.entries().filter { $0.firstSeq <= 6 }
        let c = tokens(CompactionJob.source(ofNotes: notesOnly))
        let j = job(s, [w], c: c, now: at(day: 1, hour: 12))
        _ = await j.run(stop: IdleStop())
        let r = try XCTUnwrap(w.requests.first)
        XCTAssertFalse(r.user.contains("User:") || r.user.contains("Assistant:"))
        XCTAssertTrue(r.user.hasPrefix("Conversation:\nnote of day 0 exchange 0 about"), "only the notes' sentences, one line each")
        XCTAssertEqual(r.user.components(separatedBy: "\n").count, 1 + 3)
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.map(\.sourceLevel), [1])
        XCTAssertEqual([e[0].firstSeq, e[0].lastSeq], [1, 6])
    }

    func testASpanOverCIsCutIntoConsecutivePartsAtNoteBoundariesEachWrittenOnce() async throws {
        let s = try await store(days: 2, perDay: 6)
        let w = Writer()
        let notes = try await s.entries().filter { $0.firstSeq <= 12 }
        let c = tokens(CompactionJob.source(ofNotes: Array(notes.prefix(2)))) + 1   // two notes fit, three do not
        let j = job(s, [w], c: c, now: at(day: 1, hour: 12))
        _ = await j.run(stop: IdleStop())
        let days = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(days.count, 3, "six notes, two to a part")
        XCTAssertEqual(days.map { [$0.firstSeq, $0.lastSeq] }, [[1, 4], [5, 8], [9, 12]], "consecutive, covering the span exactly once")
        XCTAssertTrue(days.allSatisfy { $0.sourceLevel == 1 })
        for r in w.requests { XCTAssertLessThanOrEqual(tokens(r.user.replacingOccurrences(of: "Conversation:\n", with: "")), c) }
    }

    func testASummaryIsWrittenOnceNeverRewrittenAndRawTurnsAndNotesAreUntouched() async throws {
        let s = try await store(days: 3)
        let before = try await s.entries().filter { $0.level == .note }
        let turnsBefore = try await s.turns(limit: 1000)
        let w = Writer()
        let j = job(s, [w], now: at(day: 2, hour: 12))
        _ = await j.run(stop: IdleStop())
        let first = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(first.count, 2)
        let before2 = w.requests.count
        _ = await j.run(stop: IdleStop())
        _ = await job(s, [w], now: at(day: 2, hour: 13)).run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, before2, "nothing is due again")
        let again = try await s.entries()
        XCTAssertEqual(again.filter { $0.level == .day }, first, "never rewritten")
        XCTAssertEqual(again.filter { $0.level == .note }, before, "the notes are untouched")
        let turnsAfter = try await s.turns(limit: 1000)
        XCTAssertEqual(turnsAfter, turnsBefore, "no raw turn is changed or deleted")
        let more = await j.hasWork()
        XCTAssertFalse(more)
    }

    func testThePeriodSummaryReadsNotesNeverADaySummaryAndTheJobsRunOldestFirst() async throws {
        let s = try await store(days: 16, perDay: 1)
        let w = Writer { r in Writer.summary("DAYMARK summary text.") }
        let notes = try await s.entries().filter { $0.firstSeq <= 28 }
        let c = tokens(CompactionJob.source(ofNotes: Array(notes))) - 1   // the period's raw turns and notes together are over c
        let j = job(s, [w], c: c, now: at(day: 15, hour: 12))
        _ = await j.run(stop: IdleStop())
        let all = try await s.entries()
        XCTAssertEqual(all.filter { $0.level == .day }.count, 15)
        XCTAssertGreaterThanOrEqual(all.filter { $0.level == .period }.count, 1)
        for r in w.requests { XCTAssertFalse(r.user.contains("DAYMARK"), "no summary is written from another summary") }
        let kinds = j.jobs.compactMap { $0["level"] as? Int }
        XCTAssertEqual(kinds.firstIndex(of: 3).map { kinds[..<$0].allSatisfy { $0 == 2 } }, true, "the days before the period that ends with them")
        let periods = all.filter { $0.level == .period }
        XCTAssertEqual(periods.first?.firstSeq, 1)
        XCTAssertEqual(periods.first?.sourceLevel, 1, "from notes: the raw turns of the period do not fit c")
        XCTAssertEqual(periods.flatMap { [$0.firstSeq, $0.lastSeq] }.sorted().last, 28)
    }

    func testARejectedSummarySavesNothingAndIsRetriedAtALaterBreak() async throws {
        let s = try await store(days: 2)
        var n = 0
        let w = Writer { r in n += 1; return n == 1 ? Writer.summary(String(repeating: "word ", count: 500) + ".") : Writer.summary() }
        let j = job(s, [w], now: at(day: 1, hour: 12))
        let first = await j.run(stop: IdleStop())
        XCTAssertFalse(first)
        XCTAssertEqual(j.rejections["notShorter"], 1)
        var e = try await s.entries().filter { $0.level == .day }
        XCTAssertTrue(e.isEmpty)
        let dueNow = await j.due()
        XCTAssertEqual(dueNow.count, 1, "still due")
        _ = await j.run(stop: IdleStop())
        e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.count, 1)
        // The same checks as a note: a number the source does not have is refused.
        let s2 = try await store(days: 2)
        let w2 = Writer { _ in Writer.summary("It was 99 degrees.") }
        let j2 = job(s2, [w2], now: at(day: 1, hour: 12))
        _ = await j2.run(stop: IdleStop())
        XCTAssertEqual(j2.rejections["numberNotInSource"], 1)
    }

    func testARejectedStretchIsCutIntoSmallerPiecesUntilTheDayIsWritten() async throws {
        let s = try await store(days: 1, perDay: 5)
        // A writer that fails any source of more than four lines and accepts a smaller one.
        let w = Writer { r in r.user.components(separatedBy: "\n").count > 4 ? Writer.summary("It was 99 degrees.") : Writer.summary() }
        let j = job(s, [w], now: at(day: 2, hour: 12))
        var passes = 0
        while passes < 8, !(await j.due()).isEmpty { _ = await j.run(stop: IdleStop()); passes += 1 }
        let due = await j.due()
        XCTAssertTrue(due.isEmpty, "the day is finished: every note is under a summary or stands for itself")
        XCTAssertGreaterThan(j.rejections["numberNotInSource"] ?? 0, 0)
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertFalse(e.isEmpty)
        XCTAssertLessThanOrEqual(passes, 6)
    }

    func testFactsAreNeverTakenFromASummaryAndAFactLineDoesNotFailIt() async throws {
        let s = try await store(days: 2)
        let w = Writer { _ in Writer.summary(facts: ["my number is 99999"]) }
        let j = job(s, [w], now: at(day: 1, hour: 12))
        _ = await j.run(stop: IdleStop())
        let facts = try await s.facts()
        XCTAssertTrue(facts.isEmpty)
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.count, 1, "the summary passed; facts travel from the notes, by code")
    }

    func testTheWriterIsTheOneThatAnsweredAndAFailedRemoteRequestFallsBackToTheLocalModel() async throws {
        let s = try await store(days: 2, route: "remote")
        var asked: [String?] = []
        let remote = Writer(route: "remote", model: "remote:big") { _ in .failed("boom") }
        let local = Writer(route: "local")
        let j = job(s, [remote, local], now: at(day: 1, hour: 12), route: { asked.append($0) })
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(asked.contains("remote"), "the route of the span's last reply picks the writers")
        XCTAssertEqual(remote.requests.count, 1)
        XCTAssertEqual(local.requests.count, 1)
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].model, "model.gguf")
        XCTAssertEqual(j.failures, 1)
    }

    func testAWriterWhoseCIsNotKnownStartsAtTheSmallestUnitSoEveryPartIsOneNoteAndNoneIsSent() async throws {
        let s = try await store(days: 2)
        let w = Writer()
        let j = job(s, [w], c: nil, now: at(day: 1, hour: 12))
        let has = await j.hasWork()
        XCTAssertFalse(has)
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(w.requests.isEmpty, "a one-note part is never sent: the note stands for it")
        let dueNow = await j.due()
        XCTAssertTrue(dueNow.isEmpty, "and the due is finished, not retried at every break")
        XCTAssertEqual(CompactionJob.request(source: "S", sourceTokens: 3), NoteRequest(system: CompactionJob.systemPrompt, user: "Conversation:\nS", maxTokens: 3))
    }

    func testANoteLargerThanCStandsForItsPartAndTheCutGoesOnWithTheNotesAfterIt() async throws {
        let s = try await store(days: 2, notes: true, noteWords: [30, 5, 5])
        let w = Writer()
        let j = job(s, [w], c: 19, now: at(day: 1, hour: 12))
        _ = await j.run(stop: IdleStop())
        let all = try await s.entries()
        let days = all.filter { $0.level == .day }
        XCTAssertEqual(days.map { [$0.firstSeq, $0.lastSeq] }, [[3, 6]], "the two small notes are summarised, the large one is not")
        XCTAssertEqual(w.requests.count, 1)
        let more = await j.due()
        XCTAssertTrue(more.isEmpty, "the due finished")
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, 1, "nothing is retried at a later break")
        let block = ContextAssembler.block(entries: all, facts: [], firstVerbatimSeq: 100, allowed: .max, timeZone: utc.timeZone, cost: tokens)
        XCTAssertEqual(Array(block.entries.map { $0.level }.prefix(2)), [.note, .day], "the note for its stretch, the summary for the rest (day two's notes follow)")
        // Every note larger than c: nothing is sent and the due is finished.
        let s2 = try await store(days: 2, notes: true, noteWords: [30])
        let w2 = Writer()
        let j2 = job(s2, [w2], c: 19, now: at(day: 1, hour: 12))
        _ = await j2.run(stop: IdleStop())
        XCTAssertTrue(w2.requests.isEmpty)
        let none = await j2.due()
        XCTAssertTrue(none.isEmpty)
    }

    func testAPartIsCutForTheWriterThatWritesItSoAFallbackWithASmallerCWritesPartsAndNothingRepeats() async throws {
        let s = try await store(days: 2, route: "remote")
        let notes = try await s.entries().filter { $0.firstSeq <= 4 }
        let small = tokens(CompactionJob.source(ofNotes: notes))   // two notes
        let remote = Writer(route: "remote", model: "remote:big") { _ in .failed("down") }
        let local = Writer(route: "local")
        let j = RollupJob(store: s, writers: { _ in [remote, local] }, limit: { w in w.route == "remote" ? 10_000 : small }, count: { [self] in tokens($0) },
                          now: { [self] in at(day: 1, hour: 12) }, calendar: { [self] in utc }, period: { .twoWeeks })
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(remote.requests.count, 2, "the remote writer is asked once per part")
        XCTAssertEqual(local.requests.count, 2)
        XCTAssertNotEqual(remote.requests[0].user, local.requests[0].user, "the part is cut again for the local writer")
        XCTAssertLessThanOrEqual(tokens(local.requests[0].user.replacingOccurrences(of: "Conversation:\n", with: "")), small)
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 4], [5, 6]], "two notes cut for the local c, then the last exchange from its raw turns")
        XCTAssertEqual(e.map { $0.model }, ["model.gguf", "model.gguf"], "written by the local writer")
        let before = remote.requests.count + local.requests.count
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(remote.requests.count + local.requests.count, before, "nothing repeats at the next break")
    }

    func testNothingStartsWhileACompactionStepHoldsTheSecondPlace() async throws {
        let s = try await store(days: 2)
        let w = Writer()
        let j = job(s, [w], now: at(day: 1, hour: 12), pending: true)
        let has = await j.hasWork()
        XCTAssertFalse(has)
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(w.requests.isEmpty)
    }

    func testASpanWhoseOnlyInputIsASingleNoteIsNotSummarisedAndTheNoteStandsForIt() async throws {
        let s = try await store(days: 2, perDay: 1)
        let w = Writer()
        let one = try await s.entries().filter { $0.firstSeq <= 2 }
        let c = tokens(CompactionJob.source(ofNotes: one)) // the day's raw turns (about twice the note) do not fit c: the input would be that one note
        let j = job(s, [w], c: c, now: at(day: 1, hour: 12))
        let has = await j.hasWork()
        XCTAssertFalse(has)
        _ = await j.run(stop: IdleStop())
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(w.requests.isEmpty, "no job, so nothing is retried at a later break")
        let all = try await s.entries()
        let block = ContextAssembler.block(entries: all, facts: [], firstVerbatimSeq: 100, allowed: .max, timeZone: utc.timeZone, cost: tokens)
        XCTAssertEqual(block.entries.map { $0.level }, [.note, .note], "the block shows the note for that stretch")
        // When the raw turns fit c the input is the raw turns, and a single-note day is summarised.
        let j2 = job(s, [w], c: 10_000, now: at(day: 1, hour: 12))
        _ = await j2.run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, 1)
        // A period over such days still gets its summary: its span holds many notes, so it is not a single-note span.
        let s3 = try await store(days: 16, perDay: 1, noteWords: [5])
        let w3 = Writer()
        let j3 = job(s3, [w3], c: 15, now: at(day: 15, hour: 12))   // a day's raw turns (20 tokens) do not fit; three notes (15 tokens) do
        _ = await j3.run(stop: IdleStop())
        let periods = try await s3.entries().filter { $0.level == .period }
        XCTAssertFalse(periods.isEmpty)
        XCTAssertEqual(periods.first?.firstSeq, 1)
        let days3 = try await s3.entries().filter { $0.level == .day }
        XCTAssertTrue(days3.isEmpty, "no single-note day was summarised")
    }

    func testWhatTheFirstWriterFindsStandingIsFinishedAndTheNextWriterIsNotAsked() async throws {
        let s = try await store(days: 2, perDay: 1)
        let one = try await s.entries().filter { $0.firstSeq <= 2 }
        let c = tokens(CompactionJob.source(ofNotes: one))   // the raw turns do not fit the first writer: its input is the one note, which stands
        let remote = Writer(route: "remote", model: "remote:small")
        let local = Writer(route: "local")
        let j = RollupJob(store: s, writers: { _ in [remote, local] }, limit: { w in w.route == "remote" ? c : 10_000 }, count: { [self] in tokens($0) },
                          now: { [self] in at(day: 1, hour: 12) }, calendar: { [self] in utc }, period: { .twoWeeks })
        let has = await j.hasWork()
        XCTAssertFalse(has, "no work is announced for a due the first writer finds standing")
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(remote.requests.isEmpty)
        XCTAssertTrue(local.requests.isEmpty, "a due the first writer finds standing is finished: the fallback writer is for a writer that is unavailable")
        let days = try await s.entries().filter { $0.level == .day }
        XCTAssertTrue(days.isEmpty)
    }

    func testSummariesAreWrittenWithAutoCompactOff() async throws {
        let store = SettingsStore.shared
        let was = store.autoCompact(forModelID: "model.gguf")
        store.setAutoCompact(false, forModelID: "model.gguf")
        defer { store.setAutoCompact(was, forModelID: "model.gguf") }
        let s = try await self.store(days: 2)
        let j = job(s, [Writer()], now: at(day: 1, hour: 12))
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.count, 1)
    }

    func testTheEarlyFoldRunsForTheOldestNotesOfTheCurrentDayWhenTheBlockIsCutAndNotOtherwise() async throws {
        let s = try await store(days: 1, perDay: 4)
        let w = Writer()
        let quiet = job(s, [w], now: at(day: 0, hour: 20))
        _ = await quiet.run(stop: IdleStop())
        XCTAssertTrue(w.requests.isEmpty, "the day is not over and the block is not cut")
        let j = job(s, [w], now: at(day: 0, hour: 20), overflow: { 7 })
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries().filter { $0.level == .day }
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 6]], "the notes that end before the first verbatim row")
        XCTAssertEqual(j.jobs.first?["early"] as? Bool, true)
    }

    func testChangingThePeriodKeepsTheSummariesAlreadyWritten() async throws {
        let s = try await store(days: 20, perDay: 1)
        let w = Writer()
        var period = RollupPeriod.twoWeeks
        let j = job(s, [w], now: at(day: 15, hour: 1), period: { period })
        _ = await j.run(stop: IdleStop())
        let p1 = try await s.entries().filter { $0.level == .period }
        XCTAssertEqual(p1.map { [$0.firstSeq, $0.lastSeq] }, [[1, 28]])
        period = .month
        let j2 = job(s, [w], now: at(day: 70), period: { period })
        _ = await j2.run(stop: IdleStop())
        let p2 = try await s.entries().filter { $0.level == .period }
        XCTAssertEqual(p2.first, p1.first, "the written period summary is untouched")
        XCTAssertEqual(Set(p2.map(\.firstSeq)).count, p2.count)
        for (i, a) in p2.enumerated() { for b in p2[(i + 1)...] { XCTAssertFalse(a.overlaps(b), "no note under two period summaries") } }
        XCTAssertEqual(p2.map { $0.lastSeq }.max(), 40)
    }

    func testTheSettingsKeyAcceptsBothPeriodsAndRefusesOthers() throws {
        let store = SettingsStore.shared
        let was = store.memory.summariseEvery
        defer { store.memory.summariseEvery = was }
        try store.set(key: "memory.summariseEvery", value: "1month")
        XCTAssertEqual(store.memory.summariseEvery, .month)
        try store.set(key: "memory.summariseEvery", value: "2weeks")
        XCTAssertEqual(store.memory.summariseEvery, .twoWeeks)
        XCTAssertThrowsError(try store.set(key: "memory.summariseEvery", value: "weekly"))
        let data = try JSONEncoder().encode(MemorySettings())
        XCTAssertEqual(try JSONDecoder().decode(MemorySettings.self, from: data).summariseEvery, .twoWeeks)
        XCTAssertEqual(MemorySettings().summariseEvery, .twoWeeks, "2 weeks is the default")
    }

    // MARK: What the prompt and search do with the summaries

    func testTheBlockShowsEachStretchOnceAtItsHighestLevelAndTheSummaryThatReachesTheVerbatimTurnsIsSkipped() {
        var notes: [MemoryEntry] = []
        for i in 0..<6 { notes.append(note(Int64(i * 10 + 1), Int64(i * 10 + 10), day: Double(i), text: "n\(i)")) }
        let days = [summary(.day, 1, 20, text: "d01"), summary(.day, 21, 40, text: "d23"), summary(.day, 41, 60, text: "d45")]
        let period = summary(.period, 1, 40, text: "P0123")
        let entries = notes + days + [period]
        func shown(_ cut: Int64) -> [String] { ContextAssembler.block(entries: entries, facts: [], firstVerbatimSeq: cut, allowed: .max, timeZone: utc.timeZone, cost: tokens).entries.map(\.text) }
        XCTAssertEqual(shown(61), ["P0123", "d45"], "the period over the days over the notes")
        XCTAssertEqual(shown(51), ["P0123", "n4"], "the day that reaches the verbatim turns is skipped and its notes that end before the cut fill in")
        XCTAssertEqual(shown(35), ["d01", "n2"], "the period reaches into the verbatim turns: its days and notes before the cut are shown")
        XCTAssertEqual(shown(21), ["d01"])
    }

    func testRecallAndTheToolLeaveOutWhatASummaryTheBlockShowsContainsAndFindItWhenTheSummaryIsCut() async throws {
        let s = try await store(days: 2, perDay: 2, words: 4)
        let notes = try await s.entries().filter { $0.level == .note }
        let day = MemoryEntry(id: UUID(), level: .day, startTs: at(day: 0), endTs: at(day: 1), firstSeq: 1, lastSeq: 8, text: "the first two days together mention zebras", model: nil)
        _ = try await s.putEntry(day)
        let search = TimelineSearch(store: s)
        // The block shows the day summary: the notes and the raw turns of its span are in the prompt as that entry.
        let shown = MemoryShown(parts: [MemoryPart(firstVerbatimSeq: 20, block: MemoryBlock(entries: [day]), tokens: 5)])
        XCTAssertTrue(shown.hides(id: notes[0].id, first: notes[0].firstSeq, last: notes[0].lastSeq, isFact: false))
        let hidden = await search.search("d0e0w0", limit: 10, excluding: MemoryBlock(entries: [day]).spans)
        XCTAssertTrue(hidden.hits.isEmpty, "nothing of the span is found: \(hidden.hits.map { $0.entry?.text ?? $0.turn.text })")
        let zebra = await search.search("zebras", limit: 10, excluding: MemoryBlock(entries: [day]).spans)
        XCTAssertTrue(zebra.hits.isEmpty, "the shown summary itself is not found")
        // Cut from the block: the summary, its notes and the raw turns are findable again.
        let cutShown = MemoryShown(parts: [MemoryPart(firstVerbatimSeq: 20, block: MemoryBlock(entries: [], cutEntries: 1), tokens: 0)])
        XCTAssertFalse(cutShown.hides(id: notes[0].id, first: notes[0].firstSeq, last: notes[0].lastSeq, isFact: false))
        let found = await search.search("d0e0w0", limit: 10, excluding: [])
        XCTAssertTrue(found.hits.contains { $0.entry?.id == notes[0].id }, "the note")
        XCTAssertTrue(found.hits.contains { $0.entry == nil && [$0.turn.seq, $0.neighbour?.seq].contains(1) }, "the raw turn")
        let summaryFound = await search.search("zebras", limit: 10, excluding: [])
        XCTAssertEqual(summaryFound.hits.compactMap(\.entry).map(\.kind), ["summary"])
        XCTAssertEqual([summaryFound.hits[0].entry?.firstSeq, summaryFound.hits[0].entry?.lastSeq], [1, 8], "a hit on a summary carries its span")
    }

    func testASummaryIsIndexedAndGetsAVectorLikeANote() async throws {
        let s = try await store(days: 1, perDay: 1)
        _ = try await s.putEntry(summary(.day, 1, 2, text: "the day mentioned aardvarks"))
        let pending = try await s.entriesWithoutVector(model: "m", limit: 10)
        XCTAssertEqual(Set(pending.map(\.kind)), ["note", "summary"])
        let hits = await TimelineSearch(store: s).search("aardvarks", limit: 5)
        XCTAssertEqual(hits.hits.compactMap(\.entry).map(\.kind), ["summary"])
    }
}
