import XCTest
@testable import Volocal

// target: sim (query building, SQLite full text, vector scan and fusion with a fake embedder: no model, audio or performance dependency)
@MainActor
final class TimelineSearchTests: XCTestCase {
    private var dirs: [URL] = []
    private let day = 86_400.0
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("search-tests-\(UUID().uuidString)")
        dirs.append(d)
        return d
    }

    private struct FakeEmbedder: QueryEmbedding {
        let modelID = "fake"
        var vectors: [String: [Float]] = [:]
        func embedQuery(_ text: String) async -> [Float]? { vectors[text] }
        func wordPieces(_ words: [String]) async -> [Int]? { nil }
    }

    /// A unit vector pointing mostly along `axis`.
    private func unit(_ axis: Int, tilt: Float = 0) -> [Float] {
        var v = [Float](repeating: 0, count: 8)
        v[axis] = 1
        v[(axis + 1) % 8] = tilt
        MemoryEmbedder.normalize(&v)
        return v
    }

    /// A store with the given rows, one per day starting at `base`. Rows with a vector get it under the fake model.
    private func store(_ rows: [(TimelineTurn.Role, String, [Float]?)]) async throws -> TimelineStore {
        let s = TimelineStore(url: tempDir().appendingPathComponent("timeline.sqlite"))
        try await s.open()
        for (i, row) in rows.enumerated() {
            let t = TimelineTurn(seq: Int64(i + 1), id: UUID(), ts: base.addingTimeInterval(Double(i) * day), role: row.0, text: row.1, raw: nil, meta: TurnMeta())
            try await s.append(t)
            if let v = row.2 { try await s.putVector(kind: "turn", ref: String(t.seq), model: "fake", vector: v, ts: t.ts, seq: t.seq) }
        }
        return s
    }

    private let conversation: [(TimelineTurn.Role, String, [Float]?)] = [
        (.user, "My sister Maya moved to Lisbon last spring.", nil),
        (.assistant, "That is a big change for her.", nil),
        (.user, "The garage door code is 4471.", nil),
        (.assistant, "Noted, I will remember the code.", nil),
        (.user, "I planted tomatoes in the garden today.", nil),
        (.assistant, "Tomatoes like a lot of sun.", nil),
    ]

    /// c04-lookup-remote (ii): the tool answered "nothing found" for the locker number. The row was covered by a note and by a day summary the block
    /// showed (plan 4.9: what a shown entry covers is excluded, it is in the prompt as that entry); once the block cuts the summary it is found.
    func testTheLockerRowIsHiddenWhileASummaryCoveringItIsShownAndFoundOnceTheSummaryIsCut() async throws {
        let s = try await store([(.user, "My locker number is 4417, please remember it.", nil), (.assistant, "I will remember locker 4417 for you.", nil),
                                 (.user, "Hello again.", nil), (.assistant, "Hi.", nil)])
        _ = try await s.putNote(MemoryEntry(id: UUID(), level: .note, startTs: base, endTs: base, firstSeq: 1, lastSeq: 2, text: "The user has locker 4417."), facts: [])
        let day = MemoryEntry(id: UUID(), level: .day, startTs: base, endTs: base, firstSeq: 1, lastSeq: 4, text: "The user mentioned a locker number of 4417.")
        _ = try await s.putEntry(day)
        let search = TimelineSearch(store: s, embedder: nil)
        let hidden = await search.search("locker number", limit: 10, excluding: MemoryBlock(entries: [day]).spans)
        XCTAssertTrue(hidden.hits.isEmpty)
        let found = await search.search("locker number", limit: 10, excluding: [])
        XCTAssertTrue(found.hits.contains { $0.entry == nil && [$0.turn.seq, $0.neighbour?.seq].contains(1) }, "the raw turn holding 4417")
    }

    // MARK: Query builder

    func testQueryDropsStopWordsQuotesTermsAndPrefixesTheLast() {
        XCTAssertEqual(SearchQuery.fts("What is the name of my sister?"), "\"name\" OR \"sister\"*")
        XCTAssertEqual(SearchQuery.termMatches("door code 4471"), ["\"door\"", "\"code\"", "\"4471\"*"])
        XCTAssertEqual(SearchQuery.fts("Maya"), "\"maya\"*")
        XCTAssertEqual(SearchQuery.fts("door code 4471"), "\"door\" OR \"code\" OR \"4471\"*")
        XCTAssertEqual(SearchQuery.fts("maya MAYA Maya"), "\"maya\"*", "a repeated term is used once")
        XCTAssertNil(SearchQuery.fts("the and of is"), "only stop words: no full-text query")
        XCTAssertNil(SearchQuery.fts("  ?!  "))
        XCTAssertLessThanOrEqual(SearchQuery.terms((0..<200).map { "word\($0)" }.joined(separator: " ")).prefix(24).count, 24)
    }

    func testHostileInputCannotActAsQuerySyntax() async throws {
        let s = try await store(conversation)
        let search = TimelineSearch(store: s, embedder: nil)
        let hostile = ["\" OR \"", "NEAR(maya, 1) * ^ : -", "maya\" OR text:\"garage", "'; DROP TABLE turns; --", "(((", "a AND NOT b", "col:maya*", "\u{0}\u{1}🙂"]
        for q in hostile {
            if let fts = SearchQuery.fts(q) {
                XCTAssertNil(fts.range(of: "[^\\p{L}\\p{N}\" *]|(?<!\")\\*", options: .regularExpression), "only quoted terms, OR and one prefix star: \(fts)")
            }
            _ = await search.search(q)
        }
        let turns = await s.count("turns")
        XCTAssertEqual(turns, conversation.count, "nothing was changed by a query")
        let out = await search.search("maya\" OR text:\"garage")
        XCTAssertEqual(Set(out.hits.map(\.turn.seq)), [1, 3], "the words are searched as words")
    }

    // MARK: Full text

    func testFullTextFindsAnExactNameAndANumberWithTheirNeighbour() async throws {
        let s = try await store(conversation)
        let search = TimelineSearch(store: s, embedder: nil)
        let name = await search.search("Where does Maya live?")
        XCTAssertEqual(name.hits.first?.turn.seq, 1)
        XCTAssertEqual(name.hits.first?.neighbour?.seq, 2, "the reply that followed comes with it")
        XCTAssertEqual(name.hits.first?.textRank, 1)
        XCTAssertFalse(name.usedVectors)
        let number = await search.search("4471")
        XCTAssertEqual(number.hits.map(\.turn.seq), [3])
        let reply = await search.search("sun")
        XCTAssertEqual(reply.hits.first?.turn.seq, 6)
        XCTAssertEqual(reply.hits.first?.neighbour?.seq, 5, "a reply brings the utterance it answered")
        let prefix = await search.search("tomat")
        XCTAssertEqual(Set(prefix.hits.map(\.turn.seq)).isSubset(of: [5, 6]), true)
        XCTAssertFalse(prefix.hits.isEmpty, "the last term matches as a prefix")
    }

    func testAHitAndItsNeighbourAreReturnedOnce() async throws {
        let s = try await store([(.user, "The garage code is 4471.", nil), (.assistant, "The garage code 4471 is noted.", nil)])
        let out = await TimelineSearch(store: s, embedder: nil).search("garage code")
        XCTAssertEqual(out.hits.count, 1)
        XCTAssertNotNil(out.hits.first?.neighbour)
    }

    func testDateFiltersApplyToBothBranches() async throws {
        var rows = conversation
        rows[0].2 = unit(0); rows[2].2 = unit(0, tilt: 0.2); rows[4].2 = unit(0, tilt: 0.4)
        let s = try await store(rows)
        let search = TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["garden garage Maya": unit(0)]))
        let all = await search.search("garden garage Maya", limit: 10)
        XCTAssertEqual(Set(all.hits.map(\.turn.seq)), [1, 3, 5])
        let from = await search.search("garden garage Maya", from: base.addingTimeInterval(1.5 * day), limit: 10)
        XCTAssertEqual(Set(from.hits.map(\.turn.seq)), [3, 5], "rows before the start date are in neither branch")
        let window = await search.search("garden garage Maya", from: base.addingTimeInterval(1.5 * day), to: base.addingTimeInterval(3.5 * day), limit: 10)
        XCTAssertEqual(window.hits.map(\.turn.seq), [3])
        XCTAssertEqual(window.vectorsScanned, 1)
        let until = await search.search("garden garage Maya", to: base.addingTimeInterval(0.5 * day), limit: 10, mode: .vector)
        XCTAssertEqual(until.hits.map(\.turn.seq), [1])
    }

    func testRowsOfTheLiveWindowAreNeverReturned() async throws {
        var rows = conversation
        for i in rows.indices { rows[i].2 = unit(0, tilt: Float(i) * 0.1) }
        let s = try await store(rows)
        let search = TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["garage code": unit(0)]))
        let out = await search.search("garage code", limit: 10, excluding: [3...6])
        XCTAssertEqual(Set(out.hits.map(\.turn.seq)).isDisjoint(with: [3, 4, 5, 6]), true)
        XCTAssertEqual(out.vectorsScanned, 2)
        XCTAssertFalse(out.hits.isEmpty)
        let partial = await search.search("Maya", limit: 10, excluding: [2...6], mode: .text)
        XCTAssertEqual(partial.hits.map(\.turn.seq), [1])
        XCTAssertNil(partial.hits.first?.neighbour, "a neighbour that is already in the prompt is not repeated")
    }

    // MARK: Fusion

    private func cands(_ seqs: [Int64], _ scores: [Double]? = nil) -> [TimelineStore.Candidate] {
        seqs.enumerated().map { TimelineStore.Candidate(seq: $1, score: scores?[$0] ?? 0) }
    }

    func testFusionOrderIsReciprocalRankWithEqualWeights() {
        let fused = TimelineSearch.fuse(text: cands([10, 20, 30]), vector: cands([30, 40, 10]))
        XCTAssertEqual(fused.map(\.seq), [30, 10, 40, 20], "found by both first; equal score and best rank: the newer row")
        XCTAssertEqual(fused[1].score, 1 / 61.0 + 1 / 63.0, accuracy: 1e-12)
        XCTAssertEqual(fused[1].textRank, 1)
        XCTAssertEqual(fused[1].vectorRank, 3)
        XCTAssertEqual(fused[3].score, 1 / 62.0, accuracy: 1e-12)
        XCTAssertNil(fused[3].vectorRank)
        XCTAssertEqual(TimelineSearch.fuse(text: cands([1, 2]), vector: cands([3, 1])).map(\.seq), [1, 3, 2], "a better single rank wins a tie")
        XCTAssertEqual(TimelineSearch.fuse(text: [], vector: cands([7, 8])).map(\.seq), [7, 8])
        XCTAssertEqual(TimelineSearch.fuse(text: cands([5]), vector: cands([6])).map(\.seq), [6, 5], "equal score and rank: the newer row")
    }

    func testTheCosineIsCarriedThroughFuseAndResolve() async throws {
        let fused = TimelineSearch.fuse(text: cands([10, 20]), vector: cands([20, 30], [0.8, 0.3]))
        XCTAssertEqual(try XCTUnwrap(fused.first { $0.seq == 20 }?.cosine), 0.8, accuracy: 1e-6)
        XCTAssertNil(fused.first { $0.seq == 10 }?.cosine)
        let s = try await store(conversation)
        let hits = try await s.resolve(TimelineSearch.fuse(text: cands([1]), vector: cands([1], [0.7])))
        XCTAssertEqual(try XCTUnwrap(hits.first?.cosine), 0.7, accuracy: 1e-6)
    }

    func testASearchRanksEveryMatchingRowWithNoDepthAndNoDefaultLimit() async throws {
        let s = try await store((1...120).map { (.user, "kitchen story number \($0)", $0 % 2 == 0 ? unit(0, tilt: Float($0) * 0.01) : unit(3)) })
        let search = TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["kitchen": unit(0)]))
        let all = await search.search("kitchen")
        XCTAssertEqual(all.ranked, 120, "no candidate depth: every row both branches match is ranked")
        XCTAssertEqual(all.textCandidates, 120)
        XCTAssertEqual(all.vectorCandidates, 120)
        XCTAssertEqual(all.hits.count, 120, "no default limit")
        let limited = await search.search("kitchen", limit: 3)
        XCTAssertEqual(limited.hits.count, 3)
    }

    func testAParaphraseIsFoundByItsVectorAndFusedWithTheWords() async throws {
        var rows = conversation
        rows[0].2 = unit(1)              // the planted turn: close to the query's vector, no shared word
        rows[2].2 = unit(4)
        rows[4].2 = unit(1, tilt: 0.9)   // second by vector, and the only full-text match
        let s = try await store(rows)
        let q = "Which sibling relocated to Portugal, tomatoes?"
        let search = TimelineSearch(store: s, embedder: FakeEmbedder(vectors: [q: unit(1)]))
        let textOnly = await search.search(q, mode: .text)
        XCTAssertFalse(textOnly.hits.contains { $0.turn.seq == 1 }, "full text alone cannot find the paraphrase")
        let out = await search.search(q)
        XCTAssertTrue(out.usedVectors)
        XCTAssertEqual(out.hits.map(\.turn.seq).prefix(2), [5, 1], "5 is found by both branches, 1 is the best vector match")
        XCTAssertEqual(out.hits.first { $0.turn.seq == 1 }?.vectorRank, 1)
        XCTAssertEqual(out.hits.first { $0.turn.seq == 1 }?.cosine ?? 0, 1, accuracy: 1e-5)
        XCTAssertNotNil(out.hits.first?.textRank)
    }

    func testWithoutVectorsOrWithoutTheModelFullTextAnswersAlone() async throws {
        let s = try await store(conversation)
        let noModel = await TimelineSearch(store: s, embedder: FakeEmbedder()).search("Maya")   // embedQuery returns nil: not loaded
        XCTAssertEqual(noModel.hits.first?.turn.seq, 1)
        XCTAssertFalse(noModel.usedVectors)
        let noVectors = await TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["Maya": unit(0)])).search("Maya")
        XCTAssertEqual(noVectors.hits.first?.turn.seq, 1)
        XCTAssertFalse(noVectors.usedVectors, "no row has a vector yet")
        // A row found by its words only still reports its similarity once it has a vector.
        try await s.putVector(kind: "turn", ref: "1", model: "fake", vector: unit(0, tilt: 1), ts: base, seq: 1)
        try await s.putVector(kind: "turn", ref: "1", model: "other-model", vector: unit(3), ts: base, seq: 1)
        let mixed = await TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["Maya": unit(0)])).search("Maya", excluding: [], mode: .text)
        XCTAssertNil(mixed.hits.first?.cosine, "text mode does not embed the query")
        let other = await s.vectorCount(model: "other-model")
        XCTAssertEqual(other, 1)
        let hybrid = await TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["Maya": unit(0)])).search("Maya")
        XCTAssertEqual(hybrid.vectorsScanned, 1, "vectors of another model are not scanned")
        XCTAssertEqual(hybrid.hits.first?.cosine ?? 0, 0.7071, accuracy: 1e-3)
    }

    // MARK: Hub sums

    private func sumOf(_ vs: [[Float]]) -> [Double] { (0..<8).map { i in vs.reduce(0) { $0 + Double($1[i]) } } }

    func testTheRunningHubSumEqualsARecomputationAfterWritesDeletesAndErase() async throws {
        let vs = [unit(0), unit(1, tilt: 0.3), unit(2), unit(0, tilt: 0.5)]
        let s = try await store(vs.enumerated().map { (.user, "turn number \($0.offset)", $0.element) })
        var hub = try await s.hubSum(model: "fake", dim: 8)
        XCTAssertEqual(hub.count, 4)
        for (a, b) in zip(hub.sum, sumOf(vs)) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        // a replaced vector takes its old one out first
        let moved = unit(3)
        try await s.putVector(kind: "turn", ref: "1", model: "fake", vector: moved, ts: base, seq: 1)
        hub = try await s.hubSum(model: "fake", dim: 8)
        for (a, b) in zip(hub.sum, sumOf([moved] + Array(vs.dropFirst()))) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        XCTAssertEqual(hub.count, 4)
        try await s.deleteVector(seq: 2, model: "fake")
        hub = try await s.hubSum(model: "fake", dim: 8)
        XCTAssertEqual(hub.count, 3)
        for (a, b) in zip(hub.sum, sumOf([moved, vs[2], vs[3]])) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        let rebuilt = try await s.rebuildHub(model: "fake", dim: 8)
        for (a, b) in zip(rebuilt.sum, hub.sum) { XCTAssertEqual(a, b, accuracy: 1e-6) }
        // a sum that no longer matches the stored vectors is rebuilt when read
        try await s.run("INSERT OR REPLACE INTO meta(key, value) VALUES('hub.fake', '99:AAAA')")
        await s.dropHubCache()
        let healed = try await s.hubSum(model: "fake", dim: 8)
        XCTAssertEqual(healed.count, 3)
        // another embedding model starts from its own vectors
        let other = try await s.hubSum(model: "other-model", dim: 8)
        XCTAssertEqual(other.count, 0)
        try await s.erase()
        let empty = try await s.hubSum(model: "fake", dim: 8)
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(empty.sum, [Double](repeating: 0, count: 8))
    }

    func testARolledBackWriteLeavesNoTraceInTheRunningSum() async throws {
        let s = try await store([(.user, "first turn here", unit(0)), (.assistant, "second turn here", unit(1))])
        let before = try await s.hubSum(model: "fake", dim: 8)
        struct Boom: Error {}
        let (a5, a6, at) = (unit(5), unit(6), base)
        do {
            try await s.transaction { st in
                try st.putVector(kind: "turn", ref: "1", model: "fake", vector: a5, ts: at, seq: 1)   // a replaced vector
                try st.putVector(kind: "turn", ref: "9", model: "fake", vector: a6, ts: at, seq: 9)
                throw Boom()
            }
            XCTFail("the transaction should have thrown")
        } catch is Boom {}
        let after = try await s.hubSum(model: "fake", dim: 8)
        XCTAssertEqual(after.count, before.count)
        for (a, b) in zip(after.sum, before.sum) { XCTAssertEqual(a, b, accuracy: 1e-9) }
        let again = try await s.rebuildHub(model: "fake", dim: 8)
        for (a, b) in zip(again.sum, after.sum) { XCTAssertEqual(a, b, accuracy: 1e-6) }
    }

    func testARowsHubMeanIsItsMeanCosineToTheOtherRowsAndExcludesTheRowItself() async throws {
        let vs = [unit(0), unit(0, tilt: 0.6), unit(4), unit(5, tilt: 0.2)]
        let s = try await store(vs.enumerated().map { (.user, "turn number \($0.offset)", $0.element) })
        let hub = try await s.hubSum(model: "fake", dim: 8)
        let scan = try await s.vectorCandidates(model: "fake", query: unit(0), from: nil, to: nil, excluding: [], hub: hub)
        for c in scan.ranked {
            let me = vs[Int(c.seq) - 1]
            let others = vs.enumerated().filter { $0.offset != Int(c.seq) - 1 }.map { zip(me, $0.element).reduce(Float(0)) { $0 + $1.0 * $1.1 } }
            XCTAssertEqual(c.hub, Double(others.reduce(0, +)) / Double(others.count), accuracy: 1e-5, "row \(c.seq)")
        }
    }

    // MARK: Vectors

    func testVectorBlobRoundTripAndScanAgainstAReference() async throws {
        let s = TimelineStore(url: tempDir().appendingPathComponent("timeline.sqlite"))
        try await s.open()
        var rng = SeededGenerator(seed: 42)
        let n = 2_500, dims = 384   // more than two scan batches
        var all: [[Float]] = []
        try await s.transaction { store in
            for i in 1...n {
                var v = (0..<dims).map { _ in Float.random(in: -1...1, using: &rng) }
                MemoryEmbedder.normalize(&v)
                all.append(v)
                try store.putVector(kind: "turn", ref: String(i), model: "m", vector: v, ts: self.base.addingTimeInterval(Double(i)), seq: Int64(i))
            }
        }
        let back = try await s.vector(kind: "turn", ref: "1234", model: "m")
        XCTAssertEqual(back, all[1233], "a stored vector reads back bit for bit")
        var q = (0..<dims).map { _ in Float.random(in: -1...1, using: &rng) }
        MemoryEmbedder.normalize(&q)
        let reference = all.enumerated().map { (seq: Int64($0.offset + 1), cos: zip($0.element, q).reduce(Float(0)) { $0 + $1.0 * $1.1 }) }
            .sorted { $0.cos > $1.cos }
        let scan = try await s.vectorCandidates(model: "m", query: q, from: nil, to: nil, excluding: [])
        XCTAssertEqual(scan.scanned, n)
        XCTAssertEqual(scan.ranked.count, n, "every scored vector is ranked")
        // The scan sums each dot product with vDSP and the reference sums in order, so two scores a few float ulps apart can
        // trade places (on the iPhone seqs 708 and 1450 did): the order must agree with the reference up to that rounding.
        let referenceCos = Dictionary(uniqueKeysWithValues: reference.map { ($0.seq, $0.cos) })
        XCTAssertEqual(Set(scan.ranked.map(\.seq)), Set(referenceCos.keys))
        for (i, (a, b)) in zip(scan.ranked, reference).enumerated() { XCTAssertEqual(try XCTUnwrap(referenceCos[a.seq]), b.cos, accuracy: 1e-5, "rank \(i + 1)") }
        XCTAssertEqual(zip(scan.ranked, scan.ranked.dropFirst()).filter { $0.score < $1.score }.count, 0, "most similar first")
        for (a, b) in zip(scan.ranked, reference) { XCTAssertEqual(Float(a.score), b.cos, accuracy: 1e-4) }
        let wrongSize = try await s.vectorCandidates(model: "m", query: Array(q.prefix(8)), from: nil, to: nil, excluding: [])
        XCTAssertTrue(wrongSize.ranked.isEmpty, "a query of another size matches nothing")
    }

    func testEveryTurnWithTextWaitsForAVectorAndOneWordIsEnough() async throws {
        let s = try await store([(.user, "Okay.", nil), (.assistant, "Sure thing", nil), (.user, "Tell me a story", nil), (.assistant, "Once upon a time there was a fox.", nil), (.user, "  \n ", nil), (.reset, "", nil)])
        let waiting = try await s.turnsWithoutVector(model: "fake", afterSeq: 0, limit: 10)
        XCTAssertEqual(waiting.map(\.seq), [1, 2, 3, 4], "no minimum of words; a turn with no text has nothing to embed")
        var backlog = await s.vectorBacklog(model: "fake")
        XCTAssertEqual(backlog, 4)
        try await s.putVector(kind: "turn", ref: "1", model: "fake", vector: unit(0), ts: base, seq: 1)
        backlog = await s.vectorBacklog(model: "fake")
        XCTAssertEqual(backlog, 3)
    }

    func testAStoredTextGivesWayOnlyWhileAJobRunIsStoppedOrAQueryWaits() {
        let abort = EmbedAbort()
        XCTAssertFalse(abort.stored)
        let run = abort.beginRun()
        abort.stop(run: run)
        XCTAssertTrue(abort.stored, "idle work was stopped during the run")
        abort.endRun(run)
        XCTAssertFalse(abort.stored, "the stop ends with its run: the newest user turn is embedded at query time")
        abort.stop(run: run)
        XCTAssertFalse(abort.stored, "a stop that arrives after the run changes nothing")
        abort.stopRun()
        XCTAssertFalse(abort.stored, "no run in progress: nothing to stop")
        let next = abort.beginRun()
        abort.stopRun()
        XCTAssertTrue(abort.requested, "the model is being freed: the run in progress stops")
        abort.endRun(next)
        // Two queries wait: stored texts give way until both have reached the model, loaded or not.
        abort.queryRequested(); abort.queryRequested()
        abort.queryArrived()
        XCTAssertTrue(abort.stored)
        abort.queryArrived()
        XCTAssertFalse(abort.stored)
        abort.queryArrived()
        abort.queryRequested()
        XCTAssertTrue(abort.queryWaiting, "an arrival that was never requested is not counted")
    }

    func testAVectorIsNotWrittenForATurnThatWasErased() async throws {
        let s = try await store([(.user, "Tell me a story", nil)])
        let turn = try await s.turn(seq: 1)!
        try await s.erase()
        try await s.putVector(of: turn, model: "fake", vector: unit(0))
        var count = await s.vectorCount(model: "fake")
        XCTAssertEqual(count, 0, "a vector that arrives after Erase memory is dropped")
        // A new row with the same number is another turn: it still waits for its own vector.
        try await s.append(TimelineTurn(seq: 1, id: UUID(), ts: base, role: .user, text: "A different first turn", raw: nil, meta: TurnMeta()))
        try await s.putVector(of: turn, model: "fake", vector: unit(0))
        count = await s.vectorCount(model: "fake")
        XCTAssertEqual(count, 0)
        let backlog = await s.vectorBacklog(model: "fake")
        XCTAssertEqual(backlog, 1)
    }

    func testAnOlderStoreGetsTheVectorColumns() async throws {
        let url = tempDir().appendingPathComponent("timeline.sqlite")
        let old = TimelineStore(url: url, migrations: Array(TimelineSchema.migrations.prefix(1)))
        try await old.open()
        try await old.append(TimelineTurn(seq: 1, id: UUID(), ts: base, role: .user, text: "A turn from before the update.", raw: nil, meta: TurnMeta()))
        await old.close()
        let s = TimelineStore(url: url)
        try await s.open()
        let version = await s.userVersion()
        XCTAssertEqual(version, TimelineSchema.migrations.count)
        try await s.putVector(kind: "turn", ref: "1", model: "fake", vector: unit(2), ts: base, seq: 1)
        let out = await TimelineSearch(store: s, embedder: FakeEmbedder(vectors: ["q": unit(2)])).search("q", mode: .vector)
        XCTAssertEqual(out.hits.map(\.turn.seq), [1])
    }

    // MARK: The model file

    func testTheSearchModelFileIsNeverAChatModel() async throws {
        let dir = tempDir()
        let files = ModelFileStore(root: dir.appendingPathComponent("models"))
        let embedder = files.finalURL(repo: EmbedderModel.repo, file: EmbedderModel.file)
        let chat = files.finalURL(repo: "someone/chat-gguf", file: "chat-q4.gguf")
        for u in [embedder, chat] {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try GGUFBuilder.unknownArch().build().write(to: u)
        }
        let meta = GGUFMetadata(name: "fixture", arch: "llama", nParams: 260_000, sizeBytes: 0, nCtxTrain: 512, chatTemplate: nil,
                                bosToken: nil, eosToken: nil, recommendedSampling: [:], tensorCount: 0, version: 3)
        let models = LocalModelStore(files: files, file: dir.appendingPathComponent("models.json"), readMeta: { _, _ in meta },
                                     cachedMeta: { _ in nil }, defaultModelPath: { nil }, forgetActive: { _ in })
        models.refresh()
        XCTAssertEqual(models.records.map(\.fileName), ["chat-q4.gguf"])
        XCTAssertTrue(EmbedderModel.isEmbedderFile("hf/CompendiumLabs/bge-small-en-v1.5-gguf/BGE-small-en-v1.5-q8_0.gguf"))
        XCTAssertFalse(EmbedderModel.isEmbedderFile("hf/x/bge-small-en-v1.5-f16.gguf"))
    }

    func testADownloadRefusedByTheGateLeavesTheModelNotDownloaded() async {
        let files = ModelFileStore(root: tempDir().appendingPathComponent("models"))
        var asked = 0
        let model = EmbedderModel(files: files, observe: false, downloader: { asked += 1; return .shared },
                                  gate: { throw NetworkGateError.offline(.download) })
        XCTAssertEqual(model.state, .notDownloaded)
        await model.download()
        XCTAssertEqual(model.state, .notDownloaded)
        XCTAssertEqual(model.downloadAttempts, 0)
        XCTAssertEqual(asked, 0, "the downloader is never reached")
        XCTAssertNil(model.path)
        XCTAssertEqual(MemoryCopy.searchState(model.state), "Not downloaded")
    }

    func testTheSearchModelGivesWayWhenItDoesNotFitBesideTheChatModel() {
        // Its own defaults: a size measured by an earlier load on this device (kept in the app's defaults) must not decide the verdict.
        let model = EmbedderModel(files: ModelFileStore(root: tempDir()), observe: false, state: .ready,
                                  defaults: UserDefaults(suiteName: "embedder-fit-\(UUID().uuidString)")!)
        let ceiling: UInt64 = 3_000 * 1_048_576
        XCTAssertTrue(model.fits(beside: 2_000 * 1_048_576, ceilingBytes: ceiling))
        XCTAssertFalse(model.fits(beside: UInt64(Double(ceiling) * 0.85) - 1_048_576, ceilingBytes: ceiling), "past the tight line with the search model added")
        XCTAssertEqual(model.reserveBytes, model.residentBytes, "on the device and not loaded: counted")
    }
}
