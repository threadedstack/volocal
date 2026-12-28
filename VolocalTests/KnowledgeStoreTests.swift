import SQLite3
import XCTest
@testable import Volocal

// target: sim (SQLite schema, install and removal of pack files: no model, audio or performance dependency)

/// A pack file written by the tests, in the format of section 4 of the knowledge plan, with the bag-of-words vectors of `FakeKnowledgeEmbedder`.
enum KnowledgeTestPack {
    struct Article { var title: String; var passages: [String] }

    static func write(to url: URL, id: String, title: String? = nil, articles: [Article], format: Int = KnowledgePackMeta.formatVersion,
                      model: String = EmbedderModel.modelID, version: String = EmbedderModel.sha256, dim: Int = EmbedderModel.dims,
                      vectorBytes: Int? = nil, metaPassages: Int? = nil) throws {
        try? FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else { throw TimelineError("open pack") }
        defer { sqlite3_close(db) }
        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw TimelineError(String(cString: sqlite3_errmsg(db))) }
        }
        try exec("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE articles(id INTEGER PRIMARY KEY, title TEXT, url TEXT, license TEXT, revision INTEGER, first_passage INTEGER, last_passage INTEGER, vector BLOB);
            CREATE TABLE passages(id INTEGER PRIMARY KEY, text TEXT, vector BLOB);
            """)
        func blob(_ v: [Float]) -> Data {
            var v = v
            if let vectorBytes { return Data(count: vectorBytes) }
            v.withUnsafeMutableBytes { _ in }
            return v.withUnsafeBytes { Data($0) }
        }
        func insert(_ sql: String, _ bind: (OpaquePointer) -> Void) throws {
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw TimelineError(String(cString: sqlite3_errmsg(db))) }
            defer { sqlite3_finalize(s) }
            bind(s)
            guard sqlite3_step(s) == SQLITE_DONE else { throw TimelineError(String(cString: sqlite3_errmsg(db))) }
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func text(_ s: OpaquePointer, _ i: Int32, _ v: String) { sqlite3_bind_text(s, i, v, -1, transient) }
        func data(_ s: OpaquePointer, _ i: Int32, _ d: Data) { d.withUnsafeBytes { _ = sqlite3_bind_blob(s, i, $0.baseAddress, Int32($0.count), transient) } }

        var passageNumber: Int64 = 0
        for (i, a) in articles.enumerated() {
            let first = passageNumber + 1
            var sum = [Float](repeating: 0, count: dim)
            for p in a.passages {
                passageNumber += 1
                let v = FakeKnowledgeEmbedder.vector(p, dim: dim)
                for k in 0..<dim { sum[k] += v[k] }
                try insert("INSERT INTO passages(id, text, vector) VALUES(?,?,?)") { s in
                    sqlite3_bind_int64(s, 1, passageNumber); text(s, 2, p); data(s, 3, blob(v))
                }
            }
            MemoryEmbedder.normalize(&sum)
            try insert("INSERT INTO articles(id, title, url, license, revision, first_passage, last_passage, vector) VALUES(?,?,?,?,?,?,?,?)") { s in
                sqlite3_bind_int64(s, 1, Int64(i + 1)); text(s, 2, a.title); text(s, 3, "https://en.wikipedia.org/wiki/\(a.title)")
                text(s, 4, "CC BY-SA 4.0"); sqlite3_bind_int64(s, 5, Int64(1000 + i)); sqlite3_bind_int64(s, 6, first); sqlite3_bind_int64(s, 7, passageNumber)
                data(s, 8, blob(sum))
            }
        }
        let meta: [(String, String)] = [("format_version", String(format)), ("pack_id", id), ("title", title ?? id), ("model_name", model), ("model_version", version),
                                        ("vector_size", String(dim)), ("data_date", "2026-12-01"), ("article_count", String(articles.count)),
                                        ("passage_count", String(metaPassages ?? Int(passageNumber)))]
        for (k, v) in meta { try insert("INSERT INTO meta(key, value) VALUES(?,?)") { s in text(s, 1, k); text(s, 2, v) } }
    }

    /// The two fixture packs: a science pack and a history pack, a few articles each.
    static let science: [Article] = [
        Article(title: "Mars", passages: [
            "Mars is the fourth planet from the Sun and is often called the Red Planet because iron oxide on its surface gives it a reddish colour that is easy to see from Earth.",
            "Mars has two small moons named Phobos and Deimos, which are thought to be captured asteroids, and its day is only slightly longer than a day on Earth.",
        ]),
        Article(title: "Photosynthesis", passages: [
            "Photosynthesis is the process by which green plants and algae use sunlight to turn carbon dioxide and water into sugar and oxygen, storing the energy of light in chemical bonds.",
            "Chlorophyll is the green pigment inside the chloroplasts of a leaf that absorbs sunlight, mostly in the red and blue parts of the spectrum, and so drives photosynthesis in plants.",
        ]),
    ]

    static let history: [Article] = [
        Article(title: "Roman Empire", passages: [
            "The Roman Empire began when Augustus became the first emperor in twenty seven BC, and it ruled lands all around the Mediterranean Sea for several centuries before the western half fell.",
            "The city of Rome was founded, according to legend, by Romulus, who built a wall on the Palatine Hill and later became the first king of the small settlement.",
        ]),
        Article(title: "Printing press", passages: [
            "Johannes Gutenberg introduced the movable type printing press in Europe around fourteen forty, which made books much cheaper and helped ideas of the Renaissance and Reformation spread quickly across the continent.",
        ]),
    ]
}

/// Bag-of-words vectors: every search term is one dimension, so closeness follows shared words, and the test packs and the queries agree.
struct FakeKnowledgeEmbedder: QueryEmbedding {
    var modelID = EmbedderModel.modelID
    var dim = EmbedderModel.dims
    var failing = false

    static func vector(_ text: String, dim: Int = EmbedderModel.dims) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        for t in SearchQuery.terms(text) {
            var h: UInt64 = 14695981039346656037
            for b in t.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            v[Int(h % UInt64(dim))] += 1
        }
        MemoryEmbedder.normalize(&v)
        return v
    }

    struct Failed: Error {}
    func embedQuery(_ text: String) async throws -> [Float] {
        if failing { throw Failed() }
        return Self.vector(text, dim: dim)
    }
    func embedPassage(_ text: String) async throws -> [Float] { try await embedQuery(text) }
    func wordPieces(_ words: [String]) async -> [Int] { [] }
}

/// Temporary directories and stores of one test.
final class KnowledgeTestEnv {
    private var dirs: [URL] = []

    func cleanUp() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    func openKnowledge() async throws -> TimelineStore {
        let s = TimelineStore.knowledge(url: tempDir().appendingPathComponent("knowledge.sqlite"))
        try await s.open()
        return s
    }

    func packFile(_ id: String, _ articles: [KnowledgeTestPack.Article]) throws -> URL {
        let url = tempDir().appendingPathComponent("\(id).vkp")
        try KnowledgeTestPack.write(to: url, id: id, articles: articles)
        return url
    }
}

final class KnowledgeStoreTests: XCTestCase {
    private let env = KnowledgeTestEnv()

    override func tearDown() { env.cleanUp(); super.tearDown() }

    private func tempDir() -> URL { env.tempDir() }
    private func openKnowledge() async throws -> TimelineStore { try await env.openKnowledge() }
    private func packFile(_ id: String, _ articles: [KnowledgeTestPack.Article]) throws -> URL { try env.packFile(id, articles) }

    private func columns(_ store: TimelineStore, _ table: String) async throws -> [String] {
        try await store.columnNames(of: table)
    }

    func testSearchTablesHaveTheSameColumnsAsMemory() async throws {
        let k = try await openKnowledge()
        let m = TimelineStore(url: tempDir().appendingPathComponent("timeline.sqlite"))
        try await m.open()
        for table in ["vectors", "search"] {
            let a = try await columns(k, table), b = try await columns(m, table)
            XCTAssertFalse(a.isEmpty)
            XCTAssertEqual(a, b, "\(table) columns")
        }
    }

    func testFileIsLeftOutOfBackupAndCreatedWithIncrementalVacuum() async throws {
        let k = try await openKnowledge()
        let mode = await k.autoVacuumMode()
        XCTAssertEqual(mode, 2)
        let values = try await k.url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let m = TimelineStore(url: tempDir().appendingPathComponent("timeline.sqlite"))
        try await m.open()
        let memoryMode = await m.autoVacuumMode()
        XCTAssertEqual(memoryMode, 0)
        let memoryValues = try await m.url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertNotEqual(memoryValues.isExcludedFromBackup, true)
    }

    func testInstallGivesBlocksAfterTheLastInUseAndDeletesThePackFile() async throws {
        let k = try await openKnowledge()
        let a = try packFile("science", KnowledgeTestPack.science)
        let installedA = try await k.installPack(file: a)
        XCTAssertEqual(installedA.passageBlock, 1...4)
        XCTAssertEqual(installedA.articleBlock, 1...2)
        XCTAssertTrue(installedA.isReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path), "the pack file is deleted after the install")
        let b = try packFile("history", KnowledgeTestPack.history)
        let installedB = try await k.installPack(file: b)
        XCTAssertEqual(installedB.passageBlock, 5...7)
        XCTAssertEqual(installedB.articleBlock, 3...4)
        let packs = try await k.installedPacks()
        XCTAssertEqual(packs.map(\.id), ["science", "history"])
        let article = try await k.articleNumber(ofPassage: 6)
        XCTAssertEqual(article, 3)
        let passage = try await k.passage(7)
        XCTAssertEqual(passage?.title, "Printing press")
        XCTAssertTrue(passage?.text.hasPrefix("Johannes Gutenberg") == true)
    }

    func testProgressReachesOne() async throws {
        let k = try await openKnowledge()
        let seen = KnowledgeProgress()
        _ = try await k.installPack(file: try packFile("science", KnowledgeTestPack.science), progress: { seen.add($0) })
        XCTAssertEqual(seen.values.last, 1)
    }

    func testPackOfAnotherModelFormatOrVectorSizeIsRefused() async throws {
        let k = try await openKnowledge()
        let cases: [(String, (URL) throws -> Void, KnowledgePackError)] = [
            ("format", { try KnowledgeTestPack.write(to: $0, id: "x", articles: KnowledgeTestPack.science, format: 2) }, .format(2)),
            ("name", { try KnowledgeTestPack.write(to: $0, id: "x", articles: KnowledgeTestPack.science, model: "other-model") },
             .model(name: "other-model", version: EmbedderModel.sha256)),
            ("version", { try KnowledgeTestPack.write(to: $0, id: "x", articles: KnowledgeTestPack.science, version: "abc") },
             .model(name: EmbedderModel.modelID, version: "abc")),
            ("size", { try KnowledgeTestPack.write(to: $0, id: "x", articles: KnowledgeTestPack.science, dim: 8) }, .vectorSize(8)),
        ]
        for (name, make, expected) in cases {
            let url = tempDir().appendingPathComponent("x.vkp")
            try make(url)
            do {
                _ = try await k.installPack(file: url)
                XCTFail("\(name): installed")
            } catch let e as KnowledgePackError {
                XCTAssertEqual(e, expected, name)
            }
            let packs = try await k.installedPacks()
            XCTAssertTrue(packs.isEmpty, "\(name): nothing recorded")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(name): the file stays")
        }
    }

    func testDamagedPackIsRefusedAndLeavesNothing() async throws {
        let k = try await openKnowledge()
        let wrongCount = tempDir().appendingPathComponent("a.vkp")
        try KnowledgeTestPack.write(to: wrongCount, id: "a", articles: KnowledgeTestPack.science, metaPassages: 99)
        let wrongBytes = tempDir().appendingPathComponent("b.vkp")
        try KnowledgeTestPack.write(to: wrongBytes, id: "b", articles: KnowledgeTestPack.science, vectorBytes: 12)
        let notAPack = tempDir().appendingPathComponent("c.vkp")
        try Data("not sqlite".utf8).write(to: notAPack)
        for url in [wrongCount, wrongBytes, notAPack] {
            do {
                _ = try await k.installPack(file: url)
                XCTFail("\(url.lastPathComponent): installed")
            } catch is KnowledgePackError {}
        }
        let packs = try await k.installedPacks()
        XCTAssertTrue(packs.isEmpty)
        let rows = await k.count("search") + k.count("vectors") + k.count("articles")
        XCTAssertEqual(rows, 0)
    }

    func testRemoveTakesEveryRowAndTheFreedSpaceGoesBack() async throws {
        let k = try await openKnowledge()
        // A pack big enough that its rows fill pages: 300 articles of 10 passages.
        let big = (0..<300).map { a in
            KnowledgeTestPack.Article(title: "Article \(a)", passages: (0..<10).map { p in
                "Article \(a) passage \(p) says that thing\(a)x\(p) happened near place\(a) during year\(p) when many people gathered to talk about topic\(a) and about everything else they could think of."
            })
        }
        _ = try await k.installPack(file: try packFile("big", big))
        _ = try await k.installPack(file: try packFile("history", KnowledgeTestPack.history))
        let full = await k.fileSize()
        try await k.removePack(id: "big")
        let after = await k.fileSize()
        let free = await k.freeBytes()
        XCTAssertLessThan(after, full, "the file is smaller after the removal")
        XCTAssertEqual(free, 0, "freed pages are released")
        let packs = try await k.installedPacks()
        XCTAssertEqual(packs.map(\.id), ["history"])
        let articles = await k.count("articles"), searchRows = await k.count("search"), vectors = await k.count("vectors")
        XCTAssertEqual(articles, 2)
        XCTAssertEqual(searchRows, 3)
        XCTAssertEqual(vectors, 3 + 2)
        let hits = try await k.ftsMatchCount("thing5x5")
        XCTAssertEqual(hits, 0)
        // Removing the other empties the file of rows.
        try await k.removePack(id: "history")
        let left = await k.count("articles") + k.count("search") + k.count("vectors")
        XCTAssertEqual(left, 0)
    }

    /// Bytes the store's files take on disk (database and write-ahead log).
    private func bytesOnDisk(_ store: TimelineStore) async -> Int64 {
        let path = await store.url.path
        return [path, path + "-wal"].reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1)[.size]) as? NSNumber)?.int64Value ?? 0) }
    }

    private func installFixtures(_ store: TimelineStore, _ names: [String]) async throws {
        for n in names {
            let src = try XCTUnwrap(Bundle(for: Self.self).url(forResource: n, withExtension: "vkp"))
            let copy = tempDir().appendingPathComponent("\(n).vkp")
            try FileManager.default.copyItem(at: src, to: copy)
            _ = try await store.installPack(file: copy)
        }
    }

    func testRemovingEveryPackGivesTheFileBackToItsEmptySize() async throws {
        let k = try await openKnowledge()
        let empty = await bytesOnDisk(k)
        try await installFixtures(k, ["knowledge-fixture", "knowledge-fixture-b"])
        let full = await bytesOnDisk(k)
        XCTAssertGreaterThan(full, empty + 5_000_000)
        try await k.removePack(id: "knowledge-fixture")
        try await k.removePack(id: "knowledge-fixture-b")
        let after = await bytesOnDisk(k)
        XCTAssertLessThan(after, empty + 1_000_000, "empty \(empty), full \(full), after \(after)")
    }

    /// 15,000 passages of varied words: enough rows that the keyword index of a removed pack, left to itself, keeps megabytes of leftovers.
    func testARemovedLargePackLeavesNoKeywordIndexBehind() async throws {
        let k = try await openKnowledge()
        let empty = await bytesOnDisk(k)
        var seed: UInt64 = 42
        func word() -> String { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return "w\(seed >> 40)" }
        let big = (0..<300).map { a in
            KnowledgeTestPack.Article(title: "Large \(a)", passages: (0..<50).map { _ in (0..<30).map { _ in word() }.joined(separator: " ") })
        }
        _ = try await k.installPack(file: try packFile("large", big))
        let full = await bytesOnDisk(k)
        XCTAssertGreaterThan(full, empty + 10_000_000)
        try await k.removePack(id: "large")
        let after = await bytesOnDisk(k)
        XCTAssertLessThan(after, empty + 1_000_000, "empty \(empty), full \(full), after \(after)")
    }

    func testRemovingOnePackGivesBackAboutItsInstalledBytes() async throws {
        let k = try await openKnowledge()
        try await installFixtures(k, ["knowledge-fixture", "knowledge-fixture-b"])
        let both = await bytesOnDisk(k)
        let packs = try await k.installedPacks()
        let b = try XCTUnwrap(packs.first { $0.id == "knowledge-fixture-b" })
        try await k.removePack(id: "knowledge-fixture-b")
        let after = await bytesOnDisk(k)
        let freed = both - after
        XCTAssertGreaterThan(Double(freed), Double(b.installedBytes) * 0.8, "freed \(freed) of \(b.installedBytes)")
        XCTAssertLessThan(Double(freed), Double(b.installedBytes) * 1.2, "freed \(freed) of \(b.installedBytes)")
    }

    func testInstallCutOffByAKillIsCleanedUpAtTheNextLaunch() async throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("knowledge.sqlite")
        let k = TimelineStore.knowledge(url: url)
        try await k.open()
        _ = try await k.installPack(file: try packFile("history", KnowledgeTestPack.history))
        // The state a kill leaves: a row `installing` and part of its passages copied.
        try await k.simulateInterruptedInstall(passages: 3, articles: 0)
        var packs = try await k.installedPacks()
        XCTAssertEqual(packs.map(\.state), ["ready", "installing"])
        await k.close()
        let again = TimelineStore.knowledge(url: url)
        try await again.open()
        try await again.cleanUpInterruptedPacks()
        packs = try await again.installedPacks()
        XCTAssertEqual(packs.map(\.id), ["history"])
        let search = await again.count("search"), vectors = await again.count("vectors")
        XCTAssertEqual(search, 3)
        XCTAssertEqual(vectors, 3 + 2)
    }

    func testCancelledInstallLeavesNothing() async throws {
        let k = try await openKnowledge()
        // 12,000 passages: three batches, so a cancellation after the first is seen before the install ends.
        let big = (0..<300).map { a in
            KnowledgeTestPack.Article(title: "Article \(a)", passages: (0..<40).map { p in "Article \(a) passage \(p) is a long enough passage of text to be stored as one passage of the pack." })
        }
        let file = try packFile("big", big)
        let box = TaskBox()
        let task = Task { try await k.installPack(file: file, progress: { _ in box.cancel() }) }
        box.task = task
        do {
            _ = try await task.value
            XCTFail("the install finished although it was cancelled")
        } catch is CancellationError {}
        let packs = try await k.installedPacks()
        XCTAssertTrue(packs.isEmpty)
        let rows = await k.count("search") + k.count("vectors") + k.count("articles")
        XCTAssertEqual(rows, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the pack file stays when the install did not finish")
    }
}

final class TaskBox: @unchecked Sendable {
    var task: Task<InstalledKnowledgePack, Error>?
    func cancel() { task?.cancel() }
}

final class KnowledgeProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Double] = []
    func add(_ v: Double) { lock.lock(); all.append(v); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return all }
}

extension TimelineStore {
    /// The column names of a table, in order.
    func columnNames(of table: String) throws -> [String] {
        let s = try statement("PRAGMA table_info(\(table))")
        defer { sqlite3_reset(s) }
        var out: [String] = []
        while sqlite3_step(s) == SQLITE_ROW { out.append(text(s, 1) ?? "") }
        return out
    }

    /// What a kill in the middle of an install leaves: a pack row that is not `ready`, with `passages` rows copied after the last block in use.
    func simulateInterruptedInstall(passages: Int, articles: Int) throws {
        let last = try installedPacks().map(\.passageBlock.upperBound).max() ?? 0
        let lastArticle = try installedPacks().map(\.articleBlock.upperBound).max() ?? 0
        try run("""
            INSERT INTO packs(id, title, articles, passages, download_bytes, installed_bytes, data_date, state, first_passage, last_passage, first_article, last_article)
            VALUES('cut', 'cut', 2, 4, 0, 0, '2026-12-01', 'installing', \(last + 1), \(last + 4), \(lastArticle + 1), \(lastArticle + 2))
            """)
        for i in 0..<passages {
            let n = last + 1 + Int64(i)
            try run("INSERT INTO search(rowid, text, kind, ref, ts) VALUES(\(n), 'half copied passage', 'passage', '\(n)', 0)")
            let v = [Float](repeating: 0.1, count: EmbedderModel.dims)
            let s = try statement("INSERT INTO vectors(kind, ref, model, dim, vec, ts, seq) VALUES('passage', ?, ?, ?, ?, 0, ?)")
            bind(s, 1, String(n)); bind(s, 2, EmbedderModel.modelID); sqlite3_bind_int64(s, 3, Int64(v.count))
            v.withUnsafeBytes { _ = sqlite3_bind_blob(s, 4, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            sqlite3_bind_int64(s, 5, n)
            try step(s)
        }
    }
}

extension TimelineStore {
    /// The first step of a removal, alone: the pack stops being searched while its rows are still there.
    func markRemoving(id: String) throws {
        let s = try statement("UPDATE packs SET state = 'removing' WHERE id = ?")
        bind(s, 1, id)
        try step(s)
    }
}
