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

    /// "How high is Mount Everest?" with the real vector of the search model (made on the Mac with the model file): the passage that holds the answer
    /// has closeness 0.8287 but a keyword rank of 136 (every passage of the article says Everest), so it is far down the fused list. It is returned,
    /// because the results are the closest rows above the cut and the keyword branch only decides the candidates.
    func testTheClosestPassageAboveTheCutIsReturnedWhateverItsFusedPlace() async throws {
        let query = "How high is Mount Everest?"
        let vector: [Float] = [-0.0509276, 0.0101292, -0.0136391, 0.0187818, -0.0551279, 0.0307218, 0.0552954, -0.0180335, -0.0142948, 0.0002077, 0.0649001, -0.0995115, 0.0163938, 0.0729564, -0.0013148, 0.0422602, 0.0155114, -0.0613658, -0.0439117, 0.0774823, 0.1032103, 0.0166368, 0.0519104, -0.0316211, 0.0799107, 0.0310784, -0.0378383, -0.0109108, -0.0271114, -0.1455952, 0.0154886, -0.0642763, 0.0667876, 0.0067214, -0.0539461, 0.0346866, -0.0406023, -0.0379666, 0.0708349, 0.0671837, 0.0080324, 0.0503952, 0.0583411, 0.028612, -0.0208058, -0.0057818, -0.0367572, 0.001904, -0.0076807, 0.0546497, -0.0080389, -0.0160495, -0.0247198, 0.0475112, -0.0222575, -0.0324276, 0.0112088, -0.0291408, 0.0714343, 0.0407192, 0.0142309, -0.034057, -0.1077355, 0.0599868, 0.0737654, 0.0263347, -0.008592, -0.0375159, -0.0558421, -0.000869, 0.0374134, 0.0472576, 0.0199127, -0.0221779, 0.0301003, -0.0772579, -0.0254572, -0.0124547, 0.0033269, -0.0718321, 0.0010834, -0.0350311, -0.0426604, 0.0061164, 0.0397655, -0.0409232, 0.049761, 0.0724987, -0.0131559, 0.0195115, -0.0248377, -0.0819533, -0.0457559, 0.0323616, -0.0708787, -0.0326752, 0.052156, 0.0204344, -0.0356908, 0.2842909, -0.0829777, 0.0465368, 0.0023597, 0.0243203, -0.0044429, -0.0384103, 0.0269597, 0.0800877, 0.0201054, -0.0675499, 0.0091091, -0.0198457, -0.0026602, -0.0024984, -0.0159067, 0.0033035, 0.0393813, -0.0306572, -0.0606607, -0.0060452, -0.0763349, 0.0091036, 0.0304507, -0.0380693, -0.0217621, -0.0057298, 0.0937953, 0.0651464, 0.0867704, 0.0252677, 0.059557, -0.0360567, -0.0010068, -0.0415491, -0.0491763, -0.0187807, 0.0405827, -0.038103, 0.0115614, 0.010771, -0.0365847, -0.0314269, 0.0168265, -0.0184531, 0.0403439, -0.0113494, -0.0449375, 0.0119283, -0.0482119, -0.0345235, -0.0129734, -0.0242801, 0.0366029, -0.0117088, 0.030497, 0.002707, -0.0612617, 0.0268869, -0.0074626, -0.0540944, 0.0121146, 0.0306604, -0.096254, -0.0111058, 0.0690054, -0.0979046, -0.0484918, 0.0323844, 0.0003978, 0.0205003, 0.0256667, 0.0564183, 0.021402, 0.0501738, 0.0681692, -0.0016657, -0.0667128, -0.0011226, -0.0435167, 0.0102021, 0.0032556, -0.0586693, -0.0120239, 0.0053301, 0.0236947, 0.011953, 0.0001526, -0.0149566, 0.0443366, 0.0113609, -0.0357262, 0.04322, -0.0577671, -0.0135784, 0.0341912, 0.0171027, 0.0110315, 0.0668134, 0.0405742, 0.0620297, 0.106487, -0.0049259, -0.0831086, 0.0160922, 0.0212165, 0.0170989, 0.0768167, 0.0465715, -0.0372923, 0.0009171, 0.0608545, -0.0358364, -0.0654882, 0.0136584, -0.0161113, -0.0720694, 0.0160809, 0.0020722, -0.0573229, -0.0211668, 0.0308326, -0.141091, -0.0233078, -0.2810537, 0.007585, 0.0519924, 0.0076392, -0.02013, 0.0065059, 0.0582171, -0.0184008, 0.0222275, 0.0045928, 0.1075214, -0.0523252, -0.0302316, 0.0016537, -0.0226256, 0.0003455, -0.0001968, 0.0464449, 0.017644, -0.0121377, 0.0426086, 0.0685022, -0.1455279, 0.0277158, -0.0293785, -0.0205274, 0.1128101, -0.0322049, -0.0370708, -0.0388329, 0.0490583, -0.0529876, 0.0179553, -0.0729443, -0.003631, -0.0230203, -0.0093989, 0.0264701, -0.0758983, -0.0430583, -0.0700018, 0.0701583, 0.0095327, 0.0136521, -0.0507051, 0.0383077, 0.0076106, 0.0088261, -0.0040084, -0.008947, 0.0178941, -0.0480446, -0.0430505, -0.0370091, 0.0138962, -0.0003552, -0.1492769, -0.0099497, -0.0357457, 0.0068114, -0.070671, -0.0432016, -0.0233757, 0.0637876, -0.037836, 0.050288, 0.0234659, 0.0531064, 0.0312246, -0.036212, -0.0237763, -0.0284466, -0.0225303, -0.0147191, 0.0514626, 0.0047315, 0.0388364, 0.0290722, 0.0858091, 0.0130126, 0.0170716, 0.0181408, -0.0122948, 0.0333694, 0.0213102, -0.0136621, -0.0111584, 0.0096058, -0.0300681, -0.0362693, 0.0632056, -0.036948, 0.0052387, -0.0689804, 0.0079926, -0.0039181, -0.1903443, -0.0381913, -0.0087828, 0.0178338, 0.0165528, -0.0542031, 0.104435, 0.04779, -0.0230942, 0.031676, -0.0161779, 0.0194959, 0.0392583, -0.0201262, 0.0089043, -0.0061018, -0.015982, 0.0549299, 0.0488419, 0.0585559, -0.0060476, 0.0632678, 0.0926077, 0.0182378, -0.0339582, 0.0172094, -0.015624, 0.0535767, -0.0552219, -0.0372113, -0.0217039, -0.0443855, 0.078752, -0.0171757, -0.0069763, 0.0902773, 0.099908, -0.0055075, 0.1000482, 0.0127939, -0.0028307, 0.0199393, 0.0216717, 0.0129762, 0.1566864, -0.042817, -0.0216422, -0.012442, 0.056262, -0.0096894, -0.0451892, 0.008986, 0.0002268, 0.0854502, -0.0499093, 0.0177911, 0.008605, -0.0116516, -0.0465039, -0.0735547, -0.0322448, 0.0735065, -0.0574573, -0.1031606, -0.0124819]
        let store = try await helper.openKnowledge()
        try await installFixture("knowledge-fixture", into: store)
        try await installFixture("knowledge-fixture-b", into: store)
        let s = KnowledgeSearch(store: store, embedder: PassageVectorEmbedder(vectors: [query: vector]), cut: 0.7671)
        let ranking = try await s.rank(query)
        let answer = try XCTUnwrap(ranking.rows.firstIndex { row in row.cosine.map { $0 > 0.82 && $0 < 0.83 } ?? false && row.vectorRank == 2 })
        XCTAssertGreaterThan(answer, 10, "the answer is far down the fused list")
        var passingBefore = 0
        for row in ranking.rows[..<answer] where Double(row.cosine ?? 0) >= 0.7671 {
            if try await s.resultPassage(row.passage) != nil { passingBefore += 1 }
        }
        XCTAssertGreaterThanOrEqual(passingBefore, 3, "in fused order three passing rows come first: the answer would have been left out")
        let results = try await s.search(query)
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.contains { $0.text.contains("8,848 m") }, "the answer is among the three results")
        XCTAssertEqual(results.map(\.cosine), results.map(\.cosine).sorted(by: >), "closest first")
        XCTAssertTrue(results.allSatisfy { Double($0.cosine) >= 0.7671 })
        // Nothing closer and above the cut was left out.
        let returned = Set(results.map(\.passage))
        for row in ranking.rows where !returned.contains(row.passage) {
            if let c = row.cosine, Double(c) >= 0.7671, let _ = try await s.resultPassage(row.passage) {
                XCTAssertLessThanOrEqual(c, results.last!.cosine)
            }
        }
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
        func results(_ q: Question) -> [Row] { Array(q.rows.filter { $0.s == 1 && $0.c >= file.cut }.sorted { $0.c > $1.c }.prefix(3)) }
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
