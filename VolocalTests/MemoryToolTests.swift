import XCTest
@testable import Volocal

private final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private func wordCount(_ text: String) -> Int { text.split(whereSeparator: { $0.isWhitespace }).count }

// target: sim (the tool over a temporary store with full-text search, the registry, the request body and the saved rows: no model, audio or performance dependency)
@MainActor
final class MemoryToolTests: XCTestCase {
    private var dirs: [URL] = []
    private let day = 86_400.0
    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    /// 2026-12-02 12:00 UTC.
    private let base = Date(timeIntervalSince1970: 1_796_212_800)

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func url() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("memtool-tests-\(UUID().uuidString)")
        dirs.append(d)
        return d.appendingPathComponent("timeline.sqlite")
    }

    /// One pair of rows per day from `base`: user and reply.
    private func store(_ rows: [(TimelineTurn.Role, String)]) async throws -> TimelineStore {
        let s = TimelineStore(url: url())
        try await s.open()
        for (i, row) in rows.enumerated() {
            try await s.append(TimelineTurn(seq: Int64(i + 1), id: UUID(), ts: base.addingTimeInterval(Double(i / 2) * day), role: row.0, text: row.1))
        }
        return s
    }

    /// Words stand in for tokens: the bound arithmetic is what is tested.
    private func words(_ text: String) -> Int { wordCount(text) }

    private func sources(_ s: TimelineStore, excluding: [ClosedRange<Int64>] = [], gate: @escaping @Sendable (MemoryHit) -> Bool = { _ in true },
                         free: Int? = nil, speed: Double? = nil, wait: TimeInterval? = nil) -> MemoryTool.Sources {
        MemoryTool.Sources(
            search: { q, from, to, limit in
                let hits = await TimelineSearch(store: s, embedder: nil).search(q, from: from, to: to, limit: limit ?? Int.max, excluding: excluding).hits
                return limit == nil ? hits.filter(gate) : hits   // the contract of the real source: no limit = the gated hits
            },
            freeCells: { free }, readSpeed: { speed }, longestWait: { wait },
            tokens: { wordCount($0) })
    }

    private func tool(_ s: TimelineStore, excluding: [ClosedRange<Int64>] = [], gate: @escaping @Sendable (MemoryHit) -> Bool = { _ in true },
                      free: Int? = nil, speed: Double? = nil, wait: TimeInterval? = nil) -> MemoryTool {
        MemoryTool(calendar: utc, sources: sources(s, excluding: excluding, gate: gate, free: free, speed: speed, wait: wait))
    }

    private func run(_ t: MemoryTool, _ args: [ToolArg]) async -> ToolResult { await t.run(ToolCall(name: t.name, args: args), context: ToolContext()) }
    private func q(_ s: String) -> ToolArg { ToolArg(key: "query", value: .string(s)) }
    private func limit(_ n: Int) -> ToolArg { ToolArg(key: "limit", value: .int(n)) }
    private func lines(_ r: ToolResult) -> [String] { (r.text ?? "").split(separator: "\n").map(String.init) }

    private let past: [(TimelineTurn.Role, String)] = [
        (.user, "My sister Dana's wedding is on June 14."), (.assistant, "I'll remember that."),
        (.user, "The garage door code is 4471."), (.assistant, "Noted, the code is safe with me."),
        (.user, "I planted tomatoes in the garden."), (.assistant, "Tomatoes like a lot of sun."),
    ]

    // MARK: Schema and spec

    func testSchemaAndSpec() {
        let t = MemoryTool(sources: sources(TimelineStore(url: url())))
        XCTAssertEqual(t.name, "search_memory")
        XCTAssertEqual(t.schema.fields.map(\.name), ["query", "from", "to", "limit"])
        XCTAssertEqual(t.schema.fields.map(\.required), [true, false, false, false])
        XCTAssertEqual(t.schema.fields.map(\.kind), [.string, .string, .string, .int])
        XCTAssertFalse(t.schema.hasBody)
        XCTAssertFalse(t.sideEffects); XCTAssertFalse(t.needsNetwork); XCTAssertFalse(t.final); XCTAssertFalse(t.requiresConfirmation)
        XCTAssertNil(t.timeout, "no time constant: a barge-in or the end of the turn ends the call")
        XCTAssertNil(ToolLimits.shared.limit(for: t))
        XCTAssertEqual(t.maxResultChars, Int.max, "the loop's trim never cuts a result the budget already bounded")
        XCTAssertTrue(t.enabled)
        XCTAssertTrue(t.description.contains("earlier"), "tells the model when to call it")
        XCTAssertEqual(t.spec, ToolSpec(name: "search_memory", description: t.description, schema: t.schema, final: false))
    }

    // MARK: Results

    func testACallReturnsDatedWholeLinesWithTheNeighbour() async throws {
        let r = await run(tool(try await store(past)), [q("garage door code")])
        XCTAssertEqual(r.kind, .ok)
        XCTAssertEqual(r.text, "[2026-12-03, user] The garage door code is 4471.\n[2026-12-03, assistant] Noted, the code is safe with me.")
        XCTAssertFalse(r.final)
    }

    func testTheResultIsNotCutByTheLoopsDefaultTrimAndNoLineIsCut() async throws {
        let long = String(repeating: "garden notes ", count: 400)   // 5,200 characters in one line
        let s = try await store((0..<10).map { ($0 % 2 == 0 ? .user : .assistant, "garden \($0) " + long) })
        let reg = ToolRegistry(); let t = tool(s); reg.register(t)
        let results = await ToolLoop(registry: reg).run([ToolCall(name: t.name, args: [q("garden")])], context: ToolContext())
        let r = try XCTUnwrap(results.first)
        let text = try XCTUnwrap(r.text)
        XCTAssertGreaterThan(text.count, 1500)
        XCTAssertFalse(text.contains("(truncated)"))
        XCTAssertEqual(lines(r).count, 10)
        XCTAssertTrue(lines(r).allSatisfy { $0.hasSuffix("garden notes") }, "every line is whole")
    }

    func testTheLiveWindowIsLeftOut() async throws {
        let r = await run(tool(try await store(past), excluding: [3...6]), [q("garage door code")])
        XCTAssertEqual(r.text, "nothing found")
    }

    func testNothingFound() async throws {
        let t = tool(try await store(past))
        for query in ["submarine", "the and of"] {
            let r = await run(t, [q(query)])
            XCTAssertEqual(r.kind, .ok, query)
            XCTAssertEqual(r.text, "nothing found", query)
        }
    }

    // MARK: Limit, gate and dates

    func testTheModelsLimitSetsHowManyHitsAndSkipsTheGate() async throws {
        let s = try await store((0..<20).map { ($0 % 2 == 0 ? .user : .assistant, "tomato note \($0)") })
        let t = tool(s, gate: { _ in false })
        let none = await run(t, [q("tomato")])
        XCTAssertEqual(none.text, "nothing found", "without a limit only the hits that pass the gate")
        let one = await run(t, [q("tomato"), limit(1)])
        XCTAssertEqual(lines(one).count, 2, "one hit: the matched turn and its neighbour")
        let three = await run(t, [q("tomato"), limit(3)])
        XCTAssertEqual(lines(three).count, 6)
        let many = await run(t, [q("tomato"), limit(500)])
        XCTAssertGreaterThan(lines(many).count, 6, "the model's own number, not a fixed one")
        let asNumber = await run(t, [q("tomato"), ToolArg(key: "limit", value: .number(2))])
        XCTAssertEqual(asNumber.kind, .error, "a whole number only")
    }

    func testWithoutALimitTheHitsThatPassTheGate() async throws {
        let s = try await store(past)
        let all = await run(tool(s, gate: { _ in true }), [q("wedding garage tomatoes")])
        XCTAssertEqual(lines(all).count, 6)
        let gated = await run(tool(s, gate: { $0.turn.text.contains("garage") }), [q("wedding garage tomatoes")])
        XCTAssertEqual(lines(gated), ["[2026-12-03, user] The garage door code is 4471.", "[2026-12-03, assistant] Noted, the code is safe with me."])
    }

    func testDateArgumentsFilterByDayInclusive() async throws {
        let t = tool(try await store(past))   // pairs on 12-02, 12-03, 12-04
        func days(_ args: [ToolArg]) async -> Set<String> {
            let r = await run(t, [q("wedding garage tomatoes code garden")] + args)
            return Set(lines(r).map { String($0.dropFirst().prefix(10)) })
        }
        let all = await days([])
        XCTAssertEqual(all, ["2026-12-02", "2026-12-03", "2026-12-04"])
        let only = await days([ToolArg(key: "from", value: .string("2026-12-03")), ToolArg(key: "to", value: .string("2026-12-03"))])
        XCTAssertEqual(only, ["2026-12-03"], "the whole of the day, both ends")
        let after = await days([ToolArg(key: "from", value: .string("2026-12-04"))])
        XCTAssertEqual(after, ["2026-12-04"])
        let before = await days([ToolArg(key: "to", value: .string("2026-12-02"))])
        XCTAssertEqual(before, ["2026-12-02"])
        let none = await run(t, [q("garage"), ToolArg(key: "to", value: .string("2026-12-01"))])
        XCTAssertEqual(none.text, "nothing found")
    }

    func testAnUnreadableDayIsAbsentAndTheSearchRuns() async throws {
        let t = tool(try await store(past))
        func days(_ args: [ToolArg]) async -> Set<String> {
            let r = await run(t, [q("wedding garage tomatoes code garden")] + args)
            XCTAssertNotEqual(r.kind, .error, "\(args)")
            return Set(lines(r).map { String($0.dropFirst().prefix(10)) })
        }
        let all = await days([])
        XCTAssertFalse(all.isEmpty)
        for text in ["last tuesday", "2026-13-40", "last week"] {
            let r = await days([ToolArg(key: "from", value: .string(text))])
            XCTAssertEqual(r, all, "from: \(text) has no lower bound")
        }
        for text in ["yesterday", "2026-12-02T23:59:59Z"] {
            let r = await days([ToolArg(key: "to", value: .string(text))])
            XCTAssertEqual(r, all, "to: \(text) has no upper bound")
        }
    }

    func testBadArgumentsGiveAnErrorResult() async throws {
        let t = tool(try await store(past))
        let cases: [[ToolArg]] = [
            [], [q("")], [q("   ")], [ToolArg(key: "query", value: .int(4))],
            [q("garage"), ToolArg(key: "to", value: .int(5))],
            [q("garage"), ToolArg(key: "limit", value: .number(2))],
            [q("garage"), ToolArg(key: "from", value: .string("2026-12-04")), ToolArg(key: "to", value: .string("2026-12-02"))],
            [q("garage"), ToolArg(key: "limit", value: .string("lots"))],
            [q("garage"), limit(0)], [q("garage"), limit(-3)],
            [q("garage"), ToolArg(key: "limit", value: .number(2.5))],
        ]
        for args in cases {
            let r = await run(t, args)
            XCTAssertEqual(r.kind, .error, "\(args)")
            XCTAssertFalse((r.text ?? "").isEmpty, "the model can read what to fix: \(args)")
        }
        // Through the loop an unparsable call is answered as an error too, and the tool is not run.
        let reg = ToolRegistry(); reg.register(t)
        var bad = ToolCall(name: t.name); bad.invalidArguments = "{oops"
        let r = await ToolLoop(registry: reg).run([bad], context: ToolContext())
        XCTAssertEqual(r.first?.kind, .error)
    }

    func testTheEndDayStopsAtTheStartOfTheNextDay() async throws {
        let s = TimelineStore(url: url()); try await s.open()
        let midnight = utc.date(from: DateComponents(year: 2026, month: 12, day: 3))!
        try await s.append(TimelineTurn(seq: 1, id: UUID(), ts: midnight.addingTimeInterval(-0.0005), role: .user, text: "tomato late"))
        try await s.append(TimelineTurn(seq: 2, id: UUID(), ts: midnight, role: .user, text: "tomato midnight"))
        let t = tool(s)
        let upTo = await run(t, [q("tomato"), ToolArg(key: "to", value: .string("2026-12-02"))])
        XCTAssertEqual(lines(upTo), ["[2026-12-02, user] tomato late"], "the last instant of the day is in, the first of the next is out")
        let from = await run(t, [q("tomato"), ToolArg(key: "from", value: .string("2026-12-03"))])
        XCTAssertEqual(lines(from), ["[2026-12-03, user] tomato midnight"])
    }

    func testThePipelinesToolIsBoundedByTheFreeCellsOfTheBudget() async throws {
        let p = VoicePipeline()
        let bound = await p.memoryTool.bound()
        let free = await p.llmManager.recallBudget(conversation: []).free
        XCTAssertNotNil(bound, "the wired tool always has the free cells to bound it")
        XCTAssertEqual(bound, free)
    }

    func testTheWiredToolReadsTheSharedMeasurementsAndWait() async throws {
        let p = VoicePipeline()
        p.recallWaitSetting = { 2 }
        p.recallMeasurements = { var m = ReadMeasurements(); m.speed.add(tokens: 400, seconds: 1); return m }
        let wait = await MemoryTool(sources: p.memoryToolSources()).bound()
        XCTAssertNotNil(wait)
        XCTAssertLessThanOrEqual(wait ?? .max, 800, "read speed 400 tok/s times the 2 s wait")
    }

    // MARK: The seam over an open timeline

    private struct SeamEmbedder: QueryEmbedding {
        let modelID = EmbedderModel.modelID
        var vectors: [String: [Float]] = [:]
        func embedQuery(_ text: String) async throws -> [Float] { vectors[text] ?? SeamEmbedder.far }
        func embedPassage(_ text: String) async throws -> [Float] { try await embedQuery(text) }
        func wordPieces(_ words: [String]) async -> [Int] { words.map { _ in 1 } }
        static var far: [Float] { var v = [Float](repeating: 0, count: 64); v[63] = 1; return v }
    }

    private func axis(_ i: Int) -> [Float] { var v = [Float](repeating: 0, count: 64); v[i] = 1; return v }

    /// Fifty filler exchanges, half ten days back and half a day ago, and, a day ago, one about a sister and one about a garage code, then Reset chat.
    private func seamPipeline(embedder: SeamEmbedder?) async throws -> (VoicePipeline, TimelineTurn) {
        let r = TimelineRecorder(store: TimelineStore(url: url()))
        await r.open()
        let old = base.addingTimeInterval(-10 * day), recent = base.addingTimeInterval(-day)
        for i in 0..<50 {
            let at = i < 25 ? old : recent   // both ranges hold enough rows for the gap rule to exist
            r.recordUser("Filler number \(i) says nothing at all.", at: at)
            r.recordAssistant("Reply number \(i) says nothing either.", raw: nil, meta: TurnMeta(), at: at)
        }
        let sister = try XCTUnwrap(r.recordUser("My sister Dana's wedding is on June 14.", at: recent))
        r.recordAssistant("I'll remember that.", raw: nil, meta: TurnMeta(), at: recent)
        r.recordUser("The garage door code is 4471.", at: recent)
        r.recordAssistant("Noted.", raw: nil, meta: TurnMeta(), at: recent)
        r.recordReset()
        await r.flush()
        var state: UInt64 = 7
        func noise() -> Float { state = state &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: state >> 11) % 2001 - 1000) / 1000 }
        for t in try await r.store.turns(fromSeq: 1, limit: 1_000) where t.role == .user || t.role == .assistant {
            var v: [Float]
            if t.seq == sister.seq { v = axis(0) } else { v = (0..<64).map { _ in noise() }; MemoryEmbedder.normalize(&v) }
            try await r.store.putVector(kind: "turn", ref: String(t.seq), model: EmbedderModel.modelID, vector: v, ts: t.ts, seq: t.seq)
        }
        let p = VoicePipeline()
        p.recallEmbedder = embedder
        await p.attachTimeline(r)
        return (p, sister)
    }

    func testTheSeamWithTheSearchModelReturnsTheRowsThatPassTheGate() async throws {
        let (p, sister) = try await seamPipeline(embedder: SeamEmbedder(vectors: ["what is my sister's wedding date": axis(0)]))
        let hits = try await p.memoryToolSearch("what is my sister's wedding date", from: nil, to: nil, limit: nil)
        XCTAssertEqual(hits.first?.turn.seq, sister.seq)
        XCTAssertLessThan(hits.count, 5, "the gate, not every ranked row")
    }

    func testTheSeamReturnsARowANoteCoversAndLeavesOutTheLiveWindow() async throws {
        let q = "what is my sister's wedding date"
        let (p, sister) = try await seamPipeline(embedder: SeamEmbedder(vectors: [q: axis(0)]))
        p.memoryShownRows = { [sister.seq...sister.seq] }   // a shown note covers the row
        let covered = try await p.memoryToolSearch(q, from: nil, to: nil, limit: nil)
        XCTAssertEqual(covered.first?.turn.seq, sister.seq, "a note summarises the row, the tool returns it")
        p.conversationHistory.append(ConversationMessage(role: .user, text: "x", seq: sister.seq))   // the row is in the live window
        let live = try await p.memoryToolSearch(q, from: nil, to: nil, limit: nil)
        XCTAssertFalse(live.contains { $0.turn.seq == sister.seq })
    }

    func testTheRowsARequestCarriesVerbatimStartWhereItsBlockLeavesOff() {
        // The RAM history still begins at row 111; the request's block leaves off before row 142.
        let start = VoicePipeline.firstVerbatim(request: 142, ram: 111)
        XCTAssertEqual(start, 142)
        XCTAssertEqual(VoicePipeline.liveWindow(start: start, nextSeq: 160), [142...159])
        XCTAssertFalse(VoicePipeline.liveWindow(start: start, nextSeq: 160).contains { $0.contains(111) }, "a row before the request's first verbatim row is searchable")
        XCTAssertEqual(VoicePipeline.firstVerbatim(request: nil, ram: 111), 111, "with no block of the request, the RAM history")
        XCTAssertEqual(VoicePipeline.liveWindow(start: nil, nextSeq: 160), [])
    }

    func testAGateThatPassesNothingLeavesTheFullTextRankingToAnswer() async throws {
        let (p, sister) = try await seamPipeline(embedder: SeamEmbedder(vectors: ["wedding": axis(9)]))
        let hits = try await p.memoryToolSearch("wedding", from: nil, to: nil, limit: nil)
        XCTAssertTrue(hits.contains { $0.turn.seq == sister.seq }, "the gate found nothing near the query; the words of the query find the row")
    }

    func testTheSeamWithoutTheSearchModelAnswersFromFullTextAndALimitReturnsExactlyThatMany() async throws {
        let (p, _) = try await seamPipeline(embedder: nil)
        let all = try await p.memoryToolSearch("garage door code", from: nil, to: nil, limit: nil)
        XCTAssertTrue(all.contains { $0.turn.text.contains("4471") }, "no gate without the model: the full-text ranking, ungated")
        for n in [1, 3, 7] {
            let few = try await p.memoryToolSearch("number says nothing", from: nil, to: nil, limit: n)
            XCTAssertEqual(few.count, n)
        }
    }

    func testTheDatesNarrowTheScanTheGateIsComputedOver() async throws {
        let (p, sister) = try await seamPipeline(embedder: SeamEmbedder(vectors: ["what is my sister's wedding date": axis(0)]))
        let q = "what is my sister's wedding date"
        let inside = try await p.memoryToolSearch(q, from: base.addingTimeInterval(-2 * day), to: base, limit: nil)
        XCTAssertEqual(inside.first?.turn.seq, sister.seq)
        let outside = try await p.memoryToolSearch(q, from: base.addingTimeInterval(-12 * day), to: base.addingTimeInterval(-9 * day), limit: nil)
        XCTAssertFalse(outside.contains { $0.turn.seq == sister.seq }, "a row outside the days is not searched")
        XCTAssertTrue(outside.allSatisfy { $0.turn.ts < base.addingTimeInterval(-9 * day) })
        let ranked = try await p.memoryToolSearch("garage door code", from: base.addingTimeInterval(-12 * day), to: base.addingTimeInterval(-9 * day), limit: 3)
        XCTAssertTrue(ranked.allSatisfy { $0.turn.ts < base.addingTimeInterval(-9 * day) })
    }

    func testACutTurnStopsTheSeamSearch() async throws {
        let (p, _) = try await seamPipeline(embedder: SeamEmbedder())
        for limit in [nil, 3] as [Int?] {
            let t = Task { try await p.memoryToolSearch("garage door code", from: nil, to: nil, limit: limit) }
            t.cancel()
            do { _ = try await t.value; XCTFail("a cancelled search must not return hits") } catch is CancellationError {} catch { XCTFail("\(error)") }
        }
    }

    func testAFailedSearchIsAnErrorResultNeverNothingFound() async throws {
        for failure in [MemorySearchError.timelineUnavailable, .failed("disk")] {
            let broken = MemoryTool.Sources(search: { _, _, _, _ in throw failure }, freeCells: { nil },
                                            readSpeed: { nil }, longestWait: { nil }, tokens: { _ in 0 })
            let r = await run(MemoryTool(sources: broken), [q("anything")])
            XCTAssertEqual(r.kind, .error)
            XCTAssertEqual(r.text, MemoryToolText.searchFailed)
            XCTAssertNotEqual(r.text, MemoryToolText.nothingFound)
        }
        // The search itself reports a store it could not read.
        let closed = TimelineStore(url: url())   // never opened
        let out = await TimelineSearch(store: closed, embedder: nil).search("tomato")
        XCTAssertNotNil(out.error)
        // And the pipeline's source says so when no saved conversation is open.
        let p = VoicePipeline()
        let r = await run(p.memoryTool, [q("anything")])
        XCTAssertEqual(r.kind, .error)
        XCTAssertEqual(r.text, MemoryToolText.searchFailed)
    }

    func testEachBlockIsCountedOnce() async throws {
        let s = try await sized()
        let counter = Counter()
        var src = sources(s, free: 100_000)
        src.tokens = { counter.bump(); return wordCount($0) }
        _ = await run(MemoryTool(calendar: utc, sources: src), [q("tomato")])
        XCTAssertLessThanOrEqual(counter.value, 10 + 1, "one count per hit and one for the separator, not one per hit over the growing text")
    }

    // MARK: The two ceilings

    /// Ten hits, each a pair of lines of 5 and 3 words after the 3-word prefix of its date and speaker: the sizes are exact.
    private func sized() async throws -> TimelineStore {
        try await store((0..<10).flatMap { i in [(TimelineTurn.Role.user, "tomato one two \(i)"), (.assistant, "ok noted")] })
    }

    func testTheFreeCellsBoundTheResultInWholeHits() async throws {
        let s = try await sized()
        let unbounded = await run(tool(s), [q("tomato")])
        XCTAssertEqual(lines(unbounded).count, 20)
        let each = words(lines(unbounded).prefix(2).joined(separator: "\n"))   // tokens of one hit
        for cells in [each, each + 1, 3 * each - 1, 3 * each, 7 * each] {
            let r = await run(tool(s, free: cells), [q("tomato")])
            XCTAssertLessThanOrEqual(words(r.text ?? ""), cells)
            XCTAssertEqual(lines(r).count % 2, 0, "whole hits only")
            XCTAssertEqual(lines(r).count / 2, min(10, cells / each), "as many whole hits as fit")
        }
        let tooSmall = await run(tool(s, free: each - 1), [q("tomato")])
        XCTAssertEqual(tooSmall.text, "nothing found", "no hit fits the free cells")
        let none = await run(tool(s, free: 0), [q("tomato")])
        XCTAssertEqual(none.text, "nothing found")
    }

    func testTheWaitBoundsTheResultAsReadSpeedTimesWait() async throws {
        let s = try await sized()
        let sizeRun = await run(tool(s), [q("tomato")])
        let each = words(lines(sizeRun).prefix(2).joined(separator: "\n"))
        let r = await run(tool(s, speed: Double(each) * 2, wait: 1.5), [q("tomato")])   // 3 hits' worth
        XCTAssertEqual(lines(r).count / 2, 3)
        XCTAssertLessThanOrEqual(words(r.text ?? ""), Int(Double(each) * 2 * 1.5))
        // The smaller of the two wins.
        let both = await run(tool(s, free: 2 * each, speed: 1000, wait: 10), [q("tomato")])
        XCTAssertLessThanOrEqual(words(both.text ?? ""), 2 * each)
        let both2 = await run(tool(s, free: 50 * each, speed: Double(each), wait: 1), [q("tomato")])
        XCTAssertLessThanOrEqual(words(both2.text ?? ""), each)
        XCTAssertEqual(lines(both2).count, 2)
    }

    func testTheBestHitIsKeptWholeWhenItAloneTakesLongerToReadThanTheWaitAllows() async throws {
        let s = try await sized()
        let sizeRun = await run(tool(s), [q("tomato")])
        let each = words(lines(sizeRun).prefix(2).joined(separator: "\n"))
        let r = await run(tool(s, free: 50 * each, speed: Double(each) / 4, wait: 1), [q("tomato")])   // a quarter of one hit's worth
        XCTAssertEqual(lines(r).count, 2, "the best hit, whole, and nothing after it")
    }

    func testAQuantityNotMeasuredYetDoesNotBound() async throws {
        let s = try await sized()
        // No read speed yet: only the free cells.
        let a = await run(tool(s, free: 4 * 10, speed: nil, wait: 1), [q("tomato")])
        XCTAssertLessThanOrEqual(words(a.text ?? ""), 40)
        XCTAssertGreaterThan(lines(a).count, 0)
        // No wait set or derived yet: only the free cells.
        let b = await run(tool(s, free: 1000, speed: 5, wait: nil), [q("tomato")])
        XCTAssertEqual(lines(b).count, 20)
        // Neither known: nothing bounds.
        let c = await run(tool(s), [q("tomato")])
        XCTAssertEqual(lines(c).count, 20)
    }

    func testTheModelsLimitStillRespectsBothCeilings() async throws {
        let s = try await sized()
        let sizeRun = await run(tool(s), [q("tomato")])
        let each = words(lines(sizeRun).prefix(2).joined(separator: "\n"))
        let r = await run(tool(s, free: 2 * each, speed: 1, wait: 1000), [q("tomato"), limit(5)])
        XCTAssertLessThanOrEqual(lines(r).count / 2, 2, "the wait is the user's, not the model's to waive")
        XCTAssertLessThanOrEqual(words(r.text ?? ""), 2 * each)
        let fewer = await run(tool(s, free: 100 * each), [q("tomato"), limit(3)])
        XCTAssertEqual(lines(fewer).count / 2, 3, "the limit still sets how many")
    }

    func testAHitThatDoesNotFitIsSkippedAndTheNextShorterOneTried() async throws {
        let s = try await store([(.user, "tomato " + String(repeating: "big ", count: 50)), (.assistant, "ok"), (.user, "tomato small"), (.assistant, "ok")])
        let r = await run(tool(s, free: 12), [q("tomato")])
        XCTAssertEqual(lines(r), ["[2026-12-03, user] tomato small", "[2026-12-03, assistant] ok"])
    }

    func testBestHitsComeFirst() async throws {
        let s = try await store([(.user, "alpha"), (.assistant, "x1"), (.user, "alpha beta gamma"), (.assistant, "x2")])
        let r = await run(tool(s), [q("alpha beta gamma")])
        XCTAssertTrue(lines(r).first?.contains("alpha beta gamma") ?? false, "the better match is first")
    }

    // MARK: Cancelling

    func testCancellingTheCallEndsItWithoutATimeout() async throws {
        let searchStarted = Flag()
        let slow = MemoryTool.Sources(search: { _, _, _, _ in searchStarted.set(); try await Task.sleep(for: .seconds(60)); return [] },
                                      freeCells: { nil }, readSpeed: { nil }, longestWait: { nil }, tokens: { _ in 0 })
        let t = MemoryTool(sources: slow)
        let reg = ToolRegistry(); reg.register(t)
        let l = ToolLoop(registry: reg)
        let began0 = Date()
        async let result = l.run([ToolCall(name: t.name, args: [q("anything")])], context: ToolContext())
        let began = await searchStarted.wait(upTo: 10)
        XCTAssertTrue(began, "the search has started before it is cancelled")
        l.cancel()
        let r = await result
        XCTAssertEqual(r.first?.kind, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(began0), 5)
    }

    // MARK: Registry and request

    func testTheSpecIsOfferedThroughTheRegistryAndTheRemoteRequestAndEveryFormat() throws {
        let p = VoicePipeline()
        p.lookAvailable = { false }
        XCTAssertTrue(p.toolRegistry.enabledSpecs().map(\.name).contains("search_memory"), "always enabled")
        let spec = try XCTUnwrap(p.toolRegistry.enabledSpecs().first { $0.name == "search_memory" })
        XCTAssertEqual(spec, p.memoryTool.spec)

        // Remote: the OpenAI tools adapter writes it into the request body.
        var cfg = RemoteServerConfig(); cfg.baseURL = "http://x:1/v1"; cfg.modelName = "m"; cfg.serverType = .llamaCpp
        let values = OpenAIToolFormat().templateTools([spec])
        let body = RemoteOpenAIProvider.requestBody(messages: [], params: .voiceDefault, config: cfg, thinkingOff: true, tools: values)
        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        let fn = try XCTUnwrap(tools.first?["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "search_memory")
        let params = try XCTUnwrap(fn["parameters"] as? [String: Any])
        XCTAssertEqual((params["properties"] as? [String: Any])?.keys.sorted(), ["from", "limit", "query", "to"])
        XCTAssertEqual(params["required"] as? [String], ["query"])
        let data = try XCTUnwrap(RemoteOpenAIProvider.encode(body, tools: values))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""name":"search_memory""#))

        // Local: every family's native format renders the same spec (a template path or the system block).
        for format in [Qwen35ToolFormat() as any ToolFormat, HermesToolFormat(), Llama3ToolFormat(), LFM2ToolFormat(), Gemma3ToolFormat(), CompactToolFormat()] {
            let text = format.systemBlock([spec]) + format.templateTools([spec]).map(\.text).joined()
            XCTAssertTrue(text.contains("search_memory"), format.id)
        }
        // A call in the family's own format parses back into the tool's arguments.
        let call = ToolCall(id: "c", name: "search_memory", args: [ToolArg(key: "query", value: .string("axolotl")), ToolArg(key: "limit", value: .int(2))])
        var parser = Qwen35ToolFormat().makeParser(tools: [spec], thinking: .off)
        let events = parser.feed(Qwen35ToolFormat().renderCalls([call])) + parser.finish()
        let parsed = events.compactMap { e -> ToolCall? in if case .call(let c) = e { return c } else { return nil } }
        XCTAssertEqual(parsed.first?.name, "search_memory")
        XCTAssertEqual(parsed.first?.args, call.args)
    }

    func testTheWordingLivesInOnePlace() throws {
        let t = MemoryTool(sources: sources(TimelineStore(url: url())))
        XCTAssertEqual(t.description, MemoryToolText.description)
        XCTAssertEqual(t.schema.fields.map(\.help), [MemoryToolText.queryHelp, MemoryToolText.fromHelp, MemoryToolText.toHelp, MemoryToolText.limitHelp])
        XCTAssertNil(t.localDescription, "one wording for the device and a remote server")
    }

    // MARK: Tool results as rows

    private func recorder() async -> TimelineRecorder {
        let r = TimelineRecorder(store: TimelineStore(url: url()))
        await r.open()
        return r
    }

    func testAToolStepIsSavedAsRowsAndRestoredWithItsExchangeInOrder() async throws {
        let r = await recorder()
        r.recordUser("what did I say about the code and the wedding")
        let c1 = ToolCall(id: "c1", name: "search_memory", args: [ToolArg(key: "query", value: .string("code"))])
        let c2 = ToolCall(id: "c2", name: "search_memory", args: [ToolArg(key: "query", value: .string("wedding"))])
        let long = String(repeating: "result line ", count: 300)   // far past the loop's old default
        let res1 = ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: long)
        let res2 = ToolResult(callID: "c2", name: "search_memory", kind: .error, text: "from is after to")
        let rows = r.recordToolStep(calls: [c1, c2], results: [res1, res2], prose: "Let me check.", rawProse: "[mood:curious:2]Let me check.", callText: "<tool_call>x</tool_call>")
        r.recordAssistant("It is 4471.", raw: "[mood:calm:2]It is 4471.", meta: TurnMeta(mood: "calm:2"))
        await r.flush()
        let saved = try await r.store.turns()
        XCTAssertEqual(saved.map(\.role), [.user, .tool, .tool, .assistant], "the rows sit between the question and the reply, in call order")
        XCTAssertEqual(saved[1].text, long, "the text as the tool returned it, nothing cut")
        XCTAssertEqual(saved[2].text, "from is after to")
        XCTAssertEqual(rows.compactMap { $0?.seq }, [saved[1].seq, saved[2].seq])

        let window = await r.restoreWindow(tokens: 100_000)
        XCTAssertEqual(window.map(\.role), [.user, .assistant, .tool, .tool, .assistant], "one step: one assistant entry with both calls")
        XCTAssertEqual(window[1].toolCalls, [c1, c2])
        XCTAssertEqual(window[1].text, "Let me check.")
        XCTAssertEqual(window[1].rawText, "[mood:curious:2]Let me check.")
        XCTAssertEqual(window[1].toolCallText, "<tool_call>x</tool_call>")
        XCTAssertEqual(window[2].toolResult, res1)
        XCTAssertEqual(window[3].toolResult, res2)
        XCTAssertEqual(window[2].id, saved[1].id)
        XCTAssertEqual(window[3].seq, saved[2].seq)
        let prompt = window.chatMessages
        XCTAssertEqual(prompt.map(\.role), [.user, .assistant, .tool, .tool, .assistant], "a prompt the model can read again")
        XCTAssertEqual(prompt[2].toolCallID, "c1"); XCTAssertEqual(prompt[3].toolCallID, "c2")
        XCTAssertEqual(prompt[2].content, long)
    }

    func testTwoStepsOfOneTurnAndATurnAfterThemRestoreInOrder() async throws {
        let r = await recorder()
        r.recordUser("first question")
        for n in 1...2 {
            let c = ToolCall(id: "k\(n)", name: "search_memory")
            r.recordToolStep(calls: [c], results: [ToolResult(callID: c.id, name: c.name, kind: .ok, text: "r\(n)")], prose: "", rawProse: nil, callText: nil)
        }
        r.recordAssistant("answer", raw: nil, meta: TurnMeta())
        r.recordUser("second question")
        r.recordAssistant("second answer", raw: nil, meta: TurnMeta())
        await r.flush()
        let window = await r.restoreWindow(tokens: 100_000)
        XCTAssertEqual(window.map(\.role), [.user, .assistant, .tool, .assistant, .tool, .assistant, .user, .assistant])
        XCTAssertEqual(window.compactMap { $0.toolResult?.text }, ["r1", "r2"])
        XCTAssertEqual(window[1].toolCalls.map(\.id), ["k1"]); XCTAssertEqual(window[3].toolCalls.map(\.id), ["k2"])
    }

    func testToolRowsAreNotSearchedAndDoNotSplitAnExchange() async throws {
        let r = await recorder()
        r.recordUser("what is the garage door code")
        let c = ToolCall(id: "c1", name: "search_memory")
        r.recordToolStep(calls: [c], results: [ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: "[2026-12-02, user] The garage door code is 4471.")], prose: "", rawProse: nil, callText: nil)
        r.recordAssistant("It is 4471.", raw: nil, meta: TurnMeta())
        await r.flush()
        let out = await TimelineSearch(store: r.store, embedder: nil).search("4471 garage")
        XCTAssertEqual(out.hits.count, 1, "the exchange is one hit")
        let hit = try XCTUnwrap(out.hits.first)
        XCTAssertNotEqual(hit.turn.role, .tool, "a tool row is never a hit")
        XCTAssertEqual(Set([hit.turn.text, hit.neighbour?.text ?? ""]), ["what is the garage door code", "It is 4471."],
                       "the question and its reply belong together with the tool row between them")
    }

    func testACrashThatLeavesOnlyAPrefixOfAStepRestoresThatPrefix() async throws {
        let r = await recorder()
        r.recordUser("question")
        let c1 = ToolCall(id: "c1", name: "search_memory"), c2 = ToolCall(id: "c2", name: "search_memory")
        r.recordToolStep(calls: [c1, c2], results: [ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: "one"),
                                                    ToolResult(callID: "c2", name: "search_memory", kind: .ok, text: "two")], prose: "", rawProse: nil, callText: nil)
        await r.flush()
        // The second row never reached the disk.
        let rows = try await r.store.turns()
        let again = TimelineRecorder(store: TimelineStore(url: url()))
        await again.open()
        for row in rows.prefix(2) { try await again.store.append(row) }
        let window = await again.restoreWindow(tokens: 100_000)
        XCTAssertEqual(window.map(\.role), [.user, .assistant, .tool])
        XCTAssertEqual(window[1].toolCalls.map(\.id), ["c1"])
        XCTAssertEqual(window.chatMessages.map(\.role), [.user, .assistant, .tool])
    }

    func testARowOfAStepThatStartsBeforeTheRowsReadIsLeftOut() async throws {
        let r = await recorder()
        r.recordUser("first")
        let c1 = ToolCall(id: "c1", name: "search_memory"), c2 = ToolCall(id: "c2", name: "search_memory")
        r.recordToolStep(calls: [c1, c2], results: [ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: "one"),
                                                    ToolResult(callID: "c2", name: "search_memory", kind: .ok, text: "two")], prose: "", rawProse: nil, callText: nil)
        r.recordAssistant("a1", raw: nil, meta: TurnMeta())
        for i in 2...5 { r.recordUser("u\(i)"); r.recordAssistant("a\(i)", raw: nil, meta: TurnMeta()) }
        await r.flush()
        // The rows read start at the second result of the step (limit 2 reads 8 rows from the end: tool 2, a1, u2 ... a5 is 11 rows).
        let window = await r.restoreWindow(tokens: 3)
        XCTAssertEqual(window.first?.role, .user)
        XCTAssertFalse(window.contains { $0.role == .tool }, "no orphan result at the start")
        var direct: [ConversationMessage] = []
        let rows = try await r.store.turns()
        direct.appendRestored(rows[2])   // the second result alone
        XCTAssertTrue(direct.isEmpty)
    }

    func testAnInterruptedReplyAfterSavedToolRowsIsNotPartOfTheWindow() async throws {
        let r = await recorder()
        r.recordUser("question")
        let c = ToolCall(id: "c1", name: "search_memory")
        r.recordToolStep(calls: [c], results: [ToolResult(callID: "c1", name: "search_memory", kind: .ok, text: "found")], prose: "Looking.", rawProse: nil, callText: nil)
        r.recordAssistant("The answer is", raw: nil, meta: TurnMeta(interrupted: true))
        await r.flush()
        let window = await r.restoreWindow(tokens: 100_000)
        XCTAssertEqual(window.map(\.role), [.user, .assistant, .tool], "the step stays, the cut reply does not")
        XCTAssertEqual(window[1].text, "Looking.")
    }

    func testAResultWithoutItsCallIsKeptAndSurfaced() async throws {
        let r = await recorder()
        r.recordUser("q")
        r.recordToolStep(calls: [], results: [ToolResult(callID: "x", name: "search_memory", kind: .ok, text: "t")], prose: "", rawProse: nil, callText: nil)
        await r.flush()
        XCTAssertEqual(r.toolStepMismatches, 1)
        let rows = try await r.store.turns()
        XCTAssertEqual(rows.last?.role, .tool)
        XCTAssertEqual(rows.last?.meta.tool?.call.name, "search_memory")
    }

    /// The section of the prompt that offers the memory tool, pinned: the file is what `validation/c03-budget.sh` compares the phone's rendered section with.
    func testTheMemoryToolSectionIsPinned() throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "memory-tool-section", withExtension: "txt"), "memory-tool-section.txt is missing from the test bundle")
        let golden = try String(contentsOf: file, encoding: .utf8)
        let p = VoicePipeline()
        XCTAssertEqual(Qwen35ToolFormat().systemBlock([p.memoryTool.spec]), golden)
    }

    /// With the memory tool always on offer the mood instruction carries the existing tool lead (V04d's wording, no new text). The file is what
    /// `validation/c03-budget.sh` puts back to the instruction's own wording before comparing with main's prompt.
    func testTheMoodInstructionCarriesTheExistingToolLeadWhenTheMemoryToolIsOnOffer() throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "memory-tool-lead", withExtension: "txt"), "memory-tool-lead.txt is missing from the test bundle")
        let lead = try String(contentsOf: file, encoding: .utf8)
        let instruction = MoodPrompt.instruction()
        XCTAssertTrue(instruction.contains("Begin every reply with"))
        let memory = VoicePipeline().memoryTool.spec
        XCTAssertEqual(PromptComposer.suffix(instruction, tools: [memory]), instruction.replacingOccurrences(of: "Begin every reply with", with: lead))
        XCTAssertEqual(lead.count, 74 + "begin every reply with".count)
        let look = LookTool().spec
        let withLook = PromptComposer.suffix(instruction, tools: [look, memory])
        XCTAssertEqual(withLook, instruction.replacingOccurrences(of: "Begin every reply with", with: "If the user wants you to look at something, read text aloud, describe or identify something, call the look tool first, with no mood tag. Otherwise begin every reply with"))
        XCTAssertEqual(PromptComposer.suffix(instruction, tools: []), instruction, "no tools: the instruction is unchanged")
        XCTAssertEqual(instruction.components(separatedBy: lead).count, 1, "the instruction itself has none of it")
    }
}
