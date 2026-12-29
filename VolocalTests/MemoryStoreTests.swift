import XCTest
@testable import Volocal

// target: sim (SQLite store, full text and vectors with a fake embedder: no model, audio, thermal, lock or performance dependency)
/// Notes, summaries and facts in the timeline store (context plan 4.2, 4.8) and in search (4.9).
@MainActor
final class MemoryStoreTests: XCTestCase {
    private var dirs: [URL] = []
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func url() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("memory-tests-\(UUID().uuidString)")
        dirs.append(d)
        return d.appendingPathComponent("timeline.sqlite")
    }

    private struct FakeEmbedder: QueryEmbedding {
        let modelID = "fake"
        var vectors: [String: [Float]] = [:]
        struct Failed: Error {}
        func embedQuery(_ text: String) async throws -> [Float] {
            guard let v = vectors[text] else { throw Failed() }
            return v
        }
        func embedPassage(_ text: String) async throws -> [Float] { try await embedQuery(text) }
        func wordPieces(_ words: [String]) async -> [Int] { [] }
    }

    private func unit(_ axis: Int) -> [Float] { var v = [Float](repeating: 0, count: 8); v[axis] = 1; return v }

    private func turn(_ seq: Int64, _ role: TimelineTurn.Role, _ text: String) -> TimelineTurn {
        TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq) * 60), role: role, text: text)
    }

    private func note(_ first: Int64, _ last: Int64, _ text: String, level: MemoryEntry.Level = .note) -> MemoryEntry {
        MemoryEntry(id: UUID(), level: level, startTs: t0.addingTimeInterval(Double(first) * 60), endTs: t0.addingTimeInterval(Double(last) * 60), firstSeq: first, lastSeq: last, text: text, model: "m")
    }

    /// A timeline of six rows about a dog and a trip, a note for each of the first two exchanges and one fact.
    private func populated() async throws -> (TimelineStore, [MemoryEntry], MemoryFact) {
        let s = TimelineStore(url: url())
        try await s.open()
        let rows: [(TimelineTurn.Role, String)] = [(.user, "my dog Biscuit turns seven on June third"), (.assistant, "Happy early birthday to Biscuit"),
                                                   (.user, "we plan a trip to Lisbon in spring"), (.assistant, "Lisbon is lovely in spring"),
                                                   (.user, "what is the weather today"), (.assistant, "sunny and warm")]
        for (i, r) in rows.enumerated() { try await s.append(turn(Int64(i + 1), r.0, r.1)) }
        let n1 = note(1, 2, "The user's dog Biscuit has a birthday in June."), n2 = note(3, 4, "A trip to Lisbon is planned for spring.")
        let r1 = try await s.putNote(n1, facts: [("my dog Biscuit turns seven on June third", 1, t0)])
        _ = try await s.putNote(n2, facts: [])
        XCTAssertTrue(r1.written); XCTAssertEqual(r1.facts.count, 1)
        return (s, [n1, n2], r1.facts[0])
    }

    // MARK: Saved, write-once, de-duplicated

    func testNotesAndFactsRoundTripAndSurviveAReopen() async throws {
        let u = url()
        let a = TimelineStore(url: u)
        try await a.open()
        let n = note(1, 4, "kept across a restart")
        _ = try await a.putNote(n, facts: [("a fact kept", 2, t0)])
        await a.close()
        let b = TimelineStore(url: u)
        try await b.open()
        let e = try await b.entries(), f = try await b.facts()
        XCTAssertEqual(e, [n])
        XCTAssertEqual(f.map(\.text), ["a fact kept"]); XCTAssertEqual(f.first?.sourceSeq, 2)
        let noted = try await b.lastNotedSeq()
        XCTAssertEqual(noted, 4)
    }

    func testANoteIsWrittenOnceAndAFactOnlyWithItsNote() async throws {
        let s = TimelineStore(url: url())
        try await s.open()
        let r1 = try await s.putNote(note(1, 4, "first"), facts: [("fact one", 1, t0)])
        let r2 = try await s.putNote(note(1, 4, "again"), facts: [("fact two", 1, t0)])
        XCTAssertTrue(r1.written); XCTAssertFalse(r2.written); XCTAssertTrue(r2.facts.isEmpty)
        let e = try await s.entries(), f = try await s.facts()
        XCTAssertEqual(e.map(\.text), ["first"]); XCTAssertEqual(f.map(\.text), ["fact one"])
    }

    func testFactsAreDeDuplicatedByCaseAccentsPunctuationAndSpacing() async throws {
        let s = TimelineStore(url: url())
        try await s.open()
        let added = try await s.putFacts([("My name is Dana", 1, t0), ("my  NAME is dana!", 2, t0), ("café is open", 3, t0), ("Cafe is open", 4, t0)])
        XCTAssertEqual(added.map(\.text), ["My name is Dana", "café is open"])
        let again = try await s.putFacts([("my name is dana", 9, t0)])
        XCTAssertTrue(again.isEmpty)
    }

    func testResetChatKeepsTheNotesAndEraseMemoryRemovesEverything() async throws {
        let r = TimelineRecorder(store: TimelineStore(url: url()))
        await r.open()
        _ = r.recordUser("hello there"); _ = r.recordAssistant("hi", raw: nil, meta: TurnMeta())
        await r.flush()
        _ = try await r.store.putNote(note(1, 2, "kept"), facts: [("kept fact", 1, t0)])
        r.recordReset()
        await r.flush()
        var e = try await r.store.entries(), f = try await r.store.facts()
        XCTAssertEqual(e.count, 1); XCTAssertEqual(f.count, 1)
        let st = await r.store.stats()
        XCTAssertEqual(st.notes, 1); XCTAssertEqual(st.summaries, 0); XCTAssertEqual(st.facts, 1)
        await r.erase()
        e = try await r.store.entries(); f = try await r.store.facts()
        XCTAssertTrue(e.isEmpty); XCTAssertTrue(f.isEmpty)
        let hits = await TimelineSearch(store: r.store).search("kept")
        XCTAssertTrue(hits.hits.isEmpty, "the search index went with them")
    }

    func testMemoryContextChangesItsVersionOnlyWhenWhatItHoldsChanges() async throws {
        let (s, _, _) = try await populated()
        let c = MemoryContext(store: s)
        await c.refresh()
        let v = c.version
        XCTAssertEqual(c.entries.count, 2); XCTAssertEqual(c.facts.count, 1); XCTAssertEqual(c.coveredThrough, 4)
        await c.refresh()
        XCTAssertEqual(c.version, v)
        _ = try await s.putNote(note(5, 6, "more"), facts: [])
        await c.refresh()
        XCTAssertGreaterThan(c.version, v); XCTAssertEqual(c.coveredThrough, 6)
    }

    // MARK: Found by search

    func testANoteAndAFactAreFoundByFullTextSearchBesideTheTurns() async throws {
        let (s, entries, fact) = try await populated()
        let out = await TimelineSearch(store: s).search("Lisbon", limit: 10)
        let kinds = out.hits.map { $0.entry?.kind ?? "turn" }
        XCTAssertTrue(kinds.contains("note")); XCTAssertTrue(kinds.contains("turn"))
        let noteHit = try XCTUnwrap(out.hits.first { $0.entry != nil })
        XCTAssertEqual(noteHit.entry?.id, entries[1].id); XCTAssertEqual(noteHit.entry?.text, entries[1].text)
        let facts = await TimelineSearch(store: s).search("Biscuit", limit: 10)
        XCTAssertEqual(facts.hits.compactMap(\.entry).filter { $0.kind == "fact" }.map(\.id), [fact.id])
        XCTAssertEqual(facts.hits.compactMap(\.entry).filter { $0.kind == "note" }.map(\.id), [entries[0].id])
    }

    func testTheLimitCoversTurnsAndNotesTogether() async throws {
        let (s, _, _) = try await populated()
        let out = await TimelineSearch(store: s).search("Lisbon spring Biscuit", limit: 2)
        XCTAssertEqual(out.hits.count, 2)
    }

    func testNothingTheBlockShowsIsFoundAndNeitherAreTheRawTurnsAShownNoteCovers() async throws {
        let (s, entries, _) = try await populated()
        // The memory block shows the first note and that note's fact (rows 1 to 2): search leaves out those rows, the note, its fact and the raw turns.
        let block = MemoryBlock(entries: [entries[0]], facts: [MemoryFact(id: UUID(), text: "x", sourceSeq: 1, ts: t0)])
        let out = await TimelineSearch(store: s).search("Biscuit", limit: 10, excluding: block.spans)
        XCTAssertTrue(out.hits.isEmpty, "the note, the fact and both raw turns of the exchange are in the prompt as the entry shown: \(out.hits.map { $0.entry?.text ?? $0.turn.text })")
        // The other exchange is still found.
        let other = await TimelineSearch(store: s).search("Lisbon", limit: 10, excluding: block.spans)
        XCTAssertEqual(other.hits.count, 2, "its note, and the exchange's turn with the reply beside it")
        let pair = try XCTUnwrap(other.hits.first { $0.entry == nil })
        XCTAssertEqual([pair.turn.seq, pair.neighbour?.seq].compactMap { $0 }.sorted(), [3, 4])
    }

    func testWhatTheCutLeftOutIsFoundAgainWithItsRawTurns() async throws {
        let (s, entries, fact) = try await populated()
        // The block was cut by the order of 4.2 and shows nothing of the first exchange: its note, its fact and its raw turns are found.
        let shownOnlyTheSecond = MemoryBlock(entries: [entries[1]])
        let out = await TimelineSearch(store: s).search("Biscuit", limit: 10, excluding: shownOnlyTheSecond.spans)
        XCTAssertEqual(Set(out.hits.map { $0.entry?.id ?? $0.turn.id }.filter { $0 == entries[0].id || $0 == fact.id }), [entries[0].id, fact.id])
        let turnHit = try XCTUnwrap(out.hits.first { $0.entry == nil })
        XCTAssertEqual([turnHit.turn.seq, turnHit.neighbour?.seq].compactMap { $0 }.sorted(), [1, 2], "both raw turns of the exchange")
    }

    func testTheLiveWindowRangeHidesTheNotesInsideIt() async throws {
        let (s, entries, _) = try await populated()
        let out = await TimelineSearch(store: s).search("Lisbon", limit: 10, excluding: [3...6])
        XCTAssertFalse(out.hits.contains { $0.entry?.id == entries[1].id })
    }

    func testNotesAndFactsAreFoundByTheirVector() async throws {
        let (s, entries, fact) = try await populated()
        let pending = try await s.entriesWithoutVector(model: "fake", limit: 10)
        XCTAssertEqual(Set(pending.map(\.kind)), ["note", "fact"])
        XCTAssertEqual(Set(pending.map(\.ref)), Set(entries.map { $0.id.uuidString } + [fact.id.uuidString]))
        for e in pending { try await s.putEntryVector(e, model: "fake", vector: e.ref == entries[1].id.uuidString ? unit(2) : unit(0)) }
        let left = try await s.entriesWithoutVector(model: "fake", limit: 10)
        XCTAssertTrue(left.isEmpty)
        // A query with no word in common is found by meaning alone.
        var embedder = FakeEmbedder()
        embedder.vectors["holiday abroad"] = unit(2)
        let out = await TimelineSearch(store: s, embedder: embedder).search("holiday abroad", limit: 3)
        XCTAssertEqual(out.hits.first?.entry?.id, entries[1].id)
        XCTAssertNotNil(out.hits.first?.cosine)
    }

    func testAVectorOfAnEntryThatWasErasedIsNotWritten() async throws {
        let (s, _, _) = try await populated()
        try await s.erase()
        try await s.putEntryVector(TimelineStore.EntryToEmbed(kind: "note", ref: UUID().uuidString, text: "gone", ts: t0, seq: 1), model: "fake", vector: unit(0))
        let n = await s.vectorCount(model: "fake")
        XCTAssertEqual(n, 0)
    }

    // MARK: The tool shows a note as a dated line

    func testTheMemoryToolRendersANoteASummaryAndAFactAsOneDatedLineEach() async throws {
        func hit(_ kind: String, _ text: String) -> MemoryHit {
            let e = MemoryEntryHit(id: UUID(), kind: kind, text: text, ts: t0, firstSeq: 1, lastSeq: 2)
            return MemoryHit(turn: TimelineTurn(seq: 1, id: e.id, ts: t0, role: .assistant, text: text), neighbour: nil, score: 1, entry: e)
        }
        let hits = [hit("note", "A trip to Lisbon is planned for spring."), hit("summary", "The week was about travel."), hit("fact", "my locker number is 4417"),
                    MemoryHit(turn: turn(9, .user, "we plan a trip to Lisbon in spring"), neighbour: turn(10, .assistant, "Lisbon is lovely in spring"), score: 1)]
        let tool = MemoryTool(sources: MemoryTool.Sources(search: { _, _, _, _ in hits }, freeCells: { nil }, readSpeed: { nil }, longestWait: { nil }, tokens: { $0.count }))
        let text = await tool.render(hits, bound: nil)
        // The lines with their dates made neutral: the pinned wording is `[<day>, note|summary|fact|user] text`.
        let neutral = text.replacingOccurrences(of: "\\d{4}-\\d{2}-\\d{2}", with: "DAY", options: .regularExpression)
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "memory-tool-entry-lines", withExtension: "txt"), "memory-tool-entry-lines.txt is missing from the test bundle")
        XCTAssertEqual(neutral, try String(contentsOf: file, encoding: .utf8))
    }
}
