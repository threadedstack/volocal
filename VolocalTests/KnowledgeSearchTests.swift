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
        } catch let e as KnowledgeSearchError {
            XCTAssertEqual(e, .embedding)
        }
    }

    func testAPackBeingRemovedIsNotSearched() async throws {
        let store = try await installed([("science", KnowledgeTestPack.science), ("history", KnowledgeTestPack.history)])
        try await store.markRemoving(id: "science")
        let r = try await search(store).search("Which planet is called the Red Planet?")
        XCTAssertFalse(r.contains { $0.title == "Mars" })
    }
}
