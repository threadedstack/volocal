import SQLite3
import XCTest
@testable import Volocal

// target: sim (the offline search over fixture packs with a fake embedder: no model, audio or performance dependency)

final class KnowledgeSearchTests: XCTestCase {
    private let helper = KnowledgeTestEnv()

    override func tearDown() { helper.cleanUp(); super.tearDown() }

    private func installed(_ packs: [(String, [KnowledgeTestPack.Article])]) async throws -> TimelineStore {
        let store = try await helper.openKnowledge()
        for (id, articles) in packs { _ = try await store.installPack(file: try helper.packFile(id, articles)) }
        return store
    }

    private func search(_ store: TimelineStore, cut: Double = 0.3) -> KnowledgeSearch {
        KnowledgeSearch(store: store, embedder: FakeKnowledgeEmbedder(), cut: cut)
    }

    func testTheArticleOfTheAnswerIsFoundAndItsPassageIsFirst() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science)])
        let results = try await search(store).search("Why is Mars called the Red Planet?")
        XCTAssertEqual(results.first?.title, "Mars")
        XCTAssertTrue(results.first?.text.contains("iron oxide") == true)
        XCTAssertLessThanOrEqual(results.count, 3)
    }

    func testTwoPacksGiveOneRankedListAndRemovingOneLeavesTheOther() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science), ("history", KnowledgeTestPack.history)])
        let s = search(store)
        let mars = try await s.search("Which planet is called the Red Planet?")
        let rome = try await s.search("Who was the first emperor of the Roman Empire?")
        XCTAssertEqual(mars.first?.title, "Mars")
        XCTAssertEqual(rome.first?.title, "Roman Empire")
        // One list: a query with a fact of each pack finds both.
        let both = try await search(store, cut: 0.15).search("red planet Mars and Augustus first emperor Roman Empire")
        XCTAssertEqual(Set(both.map(\.title)), ["Mars", "Roman Empire"])
        try await store.removePack(id: "science")
        let stillRome = try await s.search("Who was the first emperor of the Roman Empire?")
        XCTAssertEqual(stillRome.first?.title, "Roman Empire")
        let gone = try await s.search("Which planet is called the Red Planet?")
        XCTAssertFalse(gone.contains { $0.title == "Mars" })
    }

    func testNothingBelowTheCutIsReturnedAndEachResultIsJudgedAlone() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science), ("history", KnowledgeTestPack.history)])
        let ranking = try await search(store).rank("Which planet is called the Red Planet?")
        let top = try XCTUnwrap(ranking.rows.compactMap(\.cosine).max())
        let none = try await search(store, cut: Double(top) + 0.001).search("Which planet is called the Red Planet?")
        XCTAssertTrue(none.isEmpty)
        let atTop = try await search(store, cut: Double(top)).search("Which planet is called the Red Planet?")
        XCTAssertEqual(atTop.count, 1, "closeness equal to the cut passes; the second passage is below it and does not fill space")
        for cut in [0.05, 0.2, 0.4] {
            let r = try await search(store, cut: cut).search("Which planet is called the Red Planet?")
            XCTAssertTrue(r.allSatisfy { Double($0.cosine) >= cut }, "cut \(cut)")
        }
    }

    func testAQuestionOnASubjectNoPackHoldsReturnsNothingAtTheCut() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science)])
        let s = search(store, cut: 0.3)
        let r = try await s.search("How do I bake sourdough bread at home?")
        XCTAssertTrue(r.isEmpty)
    }

    func testPassagesNotSizedForAResultAreNeverReturned() async throws {
        let short = KnowledgeTestPack.Article(title: "Short", passages: [
            "Zebras have stripes.",
            "Zebras are african equids with black and white stripes that are unique to every animal, and these stripes may help to confuse predators and to keep biting flies away from the animal.",
            Array(repeating: "zebra", count: 60).joined(separator: " "),
        ])
        let store = try await installed([("animals", [short])])
        let s = search(store, cut: 0.0)
        let r = try await s.search("zebra stripes")
        XCTAssertEqual(r.count, 1)
        XCTAssertTrue(r[0].text.hasPrefix("Zebras are african"))
        let ranking = try await s.rank("zebra stripes")
        XCTAssertEqual(ranking.rows.count, 3, "the unsized passages are still ranked")
    }

    func testArticleStageLimitsThePassagesScannedToTheCandidateArticles() async throws {
        let many = (0..<30).map { a in
            KnowledgeTestPack.Article(title: "Topic \(a)", passages: (0..<4).map { p in
                "Topic \(a) paragraph \(p) is about subject\(a) and detail\(a)x\(p) which people discuss when they meet and talk about the many interesting things that happen in a normal week."
            })
        }
        let store = try await installed([("many", many + KnowledgeTestPack.science)])
        let ranking = try await search(store).rank("Why is Mars called the Red Planet?")
        XCTAssertEqual(ranking.articlesScanned, 32)
        XCTAssertEqual(ranking.candidateArticles.count, KnowledgeSearch.candidateArticles)
        XCTAssertLessThanOrEqual(ranking.passagesScanned, KnowledgeSearch.candidateArticles * 4)
        XCTAssertTrue(ranking.candidateArticles.contains(31), "the article of the answer is a candidate")
    }

    func testAnArticleOnlyTheKeywordBranchFindsIsStillACandidate() async throws {
        // 12 articles close to the query by vector; the one holding the rare word is far from it by vector but first in the keyword list.
        var articles = (0..<12).map { a in
            KnowledgeTestPack.Article(title: "Near \(a)", passages: ["volcano eruption lava magma crater ash \(a) volcano eruption lava magma crater ash is the subject of this passage about mountains that erupt with fire and smoke every year."])
        }
        articles.append(KnowledgeTestPack.Article(title: "Rare", passages: ["Obsidian forms when felsic lava cools rapidly with minimal crystal growth, and ancient peoples used the glassy stone for blades, arrowheads and mirrors in many places around the world."]))
        let store = try await installed([("v", articles)])
        let ranking = try await search(store).rank("volcano eruption obsidian")
        XCTAssertTrue(ranking.candidateArticles.contains(13))
    }

    func testNoPackIsAnError() async throws {
        let store = try await helper.openKnowledge()
        do {
            _ = try await search(store).search("anything")
            XCTFail("answered with no pack")
        } catch let e as KnowledgeSearchError {
            XCTAssertEqual(e, .noPacks)
        }
        // A pack that is not ready is not searched.
        try await store.simulateInterruptedInstall(passages: 2, articles: 0)
        do {
            _ = try await search(store).search("half copied passage")
            XCTFail("searched a pack that is not ready")
        } catch let e as KnowledgeSearchError {
            XCTAssertEqual(e, .noPacks)
        }
    }

    func testEmbeddingThatFailsThrows() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science)])
        var failing = FakeKnowledgeEmbedder()
        failing.failing = true
        do {
            _ = try await KnowledgeSearch(store: store, embedder: failing, cut: 0.3).search("Mars")
            XCTFail("answered without a vector")
        } catch is FakeKnowledgeEmbedder.Failed {}
    }

    func testAPackBeingRemovedIsNotSearched() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science), ("history", KnowledgeTestPack.history)])
        try await store.markRemoving(id: "science")
        let r = try await search(store).search("Which planet is called the Red Planet?")
        XCTAssertFalse(r.contains { $0.title == "Mars" })
    }

    // MARK: The fixture packs (real search-model vectors); the query's vector is a stored passage's own

    /// A stand-in for the search model on the fixture packs: a query is given the stored vector of the passage that holds `needle`.
    private struct PassageVectorEmbedder: QueryEmbedding {
        let modelID = EmbedderModel.modelID
        var vectors: [String: [Float]]
        struct Missing: Error {}
        func embedQuery(_ text: String) async throws -> [Float] {
            guard let v = vectors[text] else { throw Missing() }
            return v
        }
        func embedPassage(_ text: String) async throws -> [Float] { try await embedQuery(text) }
        func wordPieces(_ words: [String]) async -> [Int] { [] }
    }

    private func storedVector(pack: String, containing needle: String) throws -> [Float] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: pack, withExtension: "vkp"), "\(pack).vkp is missing from the test bundle")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var s: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT vector FROM passages WHERE text LIKE '%' || ? || '%' LIMIT 1", -1, &s, nil)
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, needle, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        XCTAssertEqual(sqlite3_step(s), SQLITE_ROW, needle)
        let n = Int(sqlite3_column_bytes(s, 0)) / 4
        return Array(UnsafeBufferPointer(start: sqlite3_column_blob(s, 0).assumingMemoryBound(to: Float.self), count: n))
    }

    private func installFixture(_ name: String, into store: TimelineStore) async throws {
        let src = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "vkp"))
        let copy = helper.tempDir().appendingPathComponent("\(name).vkp")
        try FileManager.default.copyItem(at: src, to: copy)
        _ = try await store.installPack(file: copy)
    }

    func testFixturePacksTogetherGiveOneRankedListAndRemovingOneLeavesTheOther() async throws {
        let store = try await helper.openKnowledge()
        try await installFixture("knowledge-fixture", into: store)
        try await installFixture("knowledge-fixture-b", into: store)
        let tortoise = "How long do tortoises live?", eiffel = "How tall is the Eiffel Tower?"
        let embedder = PassageVectorEmbedder(vectors: [
            tortoise: try storedVector(pack: "knowledge-fixture", containing: "Tortoises have among the longest lifespans"),
            eiffel: try storedVector(pack: "knowledge-fixture-b", containing: "The tower is 330 metres"),
            "both": try storedVector(pack: "knowledge-fixture", containing: "Tortoises have among the longest lifespans"),
        ])
        let s = KnowledgeSearch(store: store, embedder: embedder, cut: 0.9)
        let t = try await s.search(tortoise)
        XCTAssertEqual(t.first?.title, "Tortoise")
        XCTAssertTrue(t.first?.text.hasPrefix("Tortoises have among the longest lifespans") == true)
        let e = try await s.search(eiffel)
        XCTAssertEqual(e.first?.title, "Eiffel Tower")
        XCTAssertTrue(e.first?.text.contains("330 metres") == true)
        XCTAssertTrue(t.allSatisfy { $0.cosine >= 0.9 } && e.allSatisfy { $0.cosine >= 0.9 })
        // The answer of a pack is never found through the other pack's articles: numbers of the second pack follow the first's.
        XCTAssertGreaterThan(e.first?.passage ?? 0, 865)
        try await store.removePack(id: "knowledge-fixture")
        let again = try await s.search(eiffel)
        XCTAssertEqual(again.first?.title, "Eiffel Tower")
        let none = try await s.search(tortoise)
        XCTAssertFalse(none.contains { $0.title == "Tortoise" })
    }
}

/// The committed pack cut (`docs/ai/evidence/K02/calibration.json`, bundled under K02/): the cut is what the rule gives on the committed rows.
final class KnowledgeCalibrationTests: XCTestCase {
    private struct Row: Decodable { let p: Int64; let c: Double; let s: Int; let a: Int }
    private struct Question: Decodable { let id: String; let group: String; let highestSized: Double?; let rows: [Row] }
    private struct File: Decodable { let cut: Double; let questions: [Question]; let counts: [String: Counts] }
    private struct Counts: Decodable { let questions: Int; let kept: Int; let rejected: Int }

    private func load() throws -> (file: File, data: Data) {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "calibration", withExtension: "json", subdirectory: "K02"), "K02/calibration.json is a bundle resource")
        let data = try Data(contentsOf: url)
        return (try JSONDecoder().decode(File.self, from: data), data)
    }

    /// One above the highest closeness among the sized rows of every uncovered question, rounded up to 4 decimals.
    private func rule(_ qs: [Question]) -> Double {
        let highest = qs.filter { $0.group == "uncovered" }.compactMap(\.highestSized).max() ?? 0
        var cut = (highest * 10_000).rounded(.up) / 10_000
        if cut <= highest { cut += 0.0001 }
        return (cut * 10_000).rounded() / 10_000
    }

    func testTheCutIsWhatTheRuleGivesOnTheCommittedRows() throws {
        let (file, _) = try load()
        XCTAssertEqual(file.cut, rule(file.questions), accuracy: 1e-9)
        // The stored highest closeness is the highest sized row of the question's list.
        for q in file.questions where q.group == "uncovered" {
            XCTAssertEqual(q.highestSized, q.rows.filter { $0.s == 1 }.map(\.c).max(), "\(q.id)")
        }
    }

    func testNoUncoveredQuestionGetsAResultAtTheCutAndTheCountsMatchTheRows() throws {
        let (file, _) = try load()
        func results(_ q: Question) -> [Row] { Array(q.rows.filter { $0.s == 1 && $0.c >= file.cut }.prefix(3)) }
        for q in file.questions where q.group == "uncovered" { XCTAssertTrue(results(q).isEmpty, q.id) }
        for (group, counts) in file.counts {
            let qs = file.questions.filter { $0.group == group }
            let kept = qs.filter { group == "answerable" ? results($0).contains { $0.a == 1 } : !results($0).isEmpty }.count
            XCTAssertEqual(counts.questions, qs.count, group)
            XCTAssertEqual(counts.kept, kept, group)
            XCTAssertEqual(counts.rejected, qs.count - kept, group)
        }
    }

    func testTheAppReadsTheCutFromTheBundleAndItNamesTheAppsSearchModel() throws {
        let (file, data) = try load()
        let cal = try XCTUnwrap(KnowledgeCalibration.load(from: data))
        XCTAssertEqual(cal.cut, file.cut)
        XCTAssertTrue(cal.isForThisApp, "the calibration names the app's search model, its version and the pack format")
        XCTAssertEqual(KnowledgeCalibration.shipped, cal)
    }
}
