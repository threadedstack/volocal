import Foundation
import SQLite3

private let logger = VLog.logger("knowledge")

/// Why a pack file cannot be installed.
enum KnowledgePackError: Error, Equatable, CustomStringConvertible {
    case unreadable(String)
    case format(Int)
    case model(name: String, version: String)
    case vectorSize(Int)
    case corrupt(String)
    case alreadyInstalled(String)

    var description: String {
        switch self {
        case .unreadable(let why): return "pack file cannot be read: \(why)"
        case .format(let v): return "pack format \(v) is not the app's (\(KnowledgePackMeta.formatVersion))"
        case .model(let n, let v): return "pack was made with another search model: \(n) \(v)"
        case .vectorSize(let n): return "pack vector size \(n) is not the app's (\(EmbedderModel.dims))"
        case .corrupt(let why): return "pack file is damaged: \(why)"
        case .alreadyInstalled(let id): return "pack \(id) is already installed"
        }
    }
}

/// The `meta` table of a pack file (`<id>.vkp`, one SQLite file, section 4 of the knowledge plan).
///
/// Pack file tables (numbers are local to the file and start at 1, the app gives each pack a block of numbers at install):
/// - `meta(key TEXT PRIMARY KEY, value TEXT)`: `format_version`, `pack_id`, `title`, `model_name`, `model_version`, `vector_size`, `data_date`,
///   `article_count`, `passage_count`.
/// - `articles(id INTEGER PRIMARY KEY, title, url, license, revision INTEGER, first_passage, last_passage, vector BLOB)`: one row per article, its passages
///   are the numbers `first_passage...last_passage`; `vector` is the article's own vector (the normalised average of its passage vectors).
/// - `passages(id INTEGER PRIMARY KEY, text, vector BLOB)`: `vector` is `vector_size` little-endian float32 numbers, L2-normalised.
struct KnowledgePackMeta: Equatable, Sendable {
    static let formatVersion = 1

    var format: Int
    var id: String
    var title: String
    var modelName: String
    var modelVersion: String
    var vectorSize: Int
    var dataDate: String
    var articles: Int
    var passages: Int

    /// Reads `meta` from a pack file without touching the rest of it.
    static func read(_ url: URL) throws -> KnowledgePackMeta {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            let why = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open"
            sqlite3_close(handle)
            throw KnowledgePackError.unreadable(why)
        }
        defer { sqlite3_close(handle) }
        var values: [String: String] = [:]
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT key, value FROM meta", -1, &s, nil) == SQLITE_OK, let s else {
            throw KnowledgePackError.unreadable(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(s) }
        while sqlite3_step(s) == SQLITE_ROW {
            if let k = sqlite3_column_text(s, 0), let v = sqlite3_column_text(s, 1) { values[String(cString: k)] = String(cString: v) }
        }
        func int(_ key: String) throws -> Int {
            guard let v = values[key].flatMap(Int.init) else { throw KnowledgePackError.corrupt("meta \(key)") }
            return v
        }
        func str(_ key: String) throws -> String {
            guard let v = values[key], !v.isEmpty else { throw KnowledgePackError.corrupt("meta \(key)") }
            return v
        }
        return KnowledgePackMeta(format: try int("format_version"), id: try str("pack_id"), title: try str("title"), modelName: try str("model_name"),
                                 modelVersion: try str("model_version"), vectorSize: try int("vector_size"), dataDate: try str("data_date"),
                                 articles: try int("article_count"), passages: try int("passage_count"))
    }

    /// Refuses a pack that was not made with the app's own search model, format and vector size (section 4).
    func validateForApp() throws {
        guard format == Self.formatVersion else { throw KnowledgePackError.format(format) }
        guard modelName == EmbedderModel.modelID, modelVersion == EmbedderModel.sha256 else {
            throw KnowledgePackError.model(name: modelName, version: modelVersion)
        }
        guard vectorSize == EmbedderModel.dims else { throw KnowledgePackError.vectorSize(vectorSize) }
    }
}

/// One installed pack, as the `packs` table holds it.
struct InstalledKnowledgePack: Equatable, Sendable {
    var id: String
    var title: String
    var articles: Int
    var passages: Int
    var downloadBytes: Int64
    var installedBytes: Int64
    var dataDate: String
    /// `installing`, `ready` or `removing`. Only `ready` packs are searched.
    var state: String
    /// The block of passage and article numbers the pack owns in this file.
    var passageBlock: ClosedRange<Int64>
    var articleBlock: ClosedRange<Int64>

    var isReady: Bool { state == "ready" }
}

/// Schema of `knowledge.sqlite` (section 5 of the knowledge plan): memory search's `vectors` and `search` tables with the same columns (a test
/// compares them), plus `packs`, `articles` and an index on `vectors(kind, seq)`.
///
/// A passage is `kind = 'passage'`: its number is the row id in `search` and the `seq` and `ref` of its vector. An article's own vector is
/// `kind = 'article'`, with its article number as `seq` and `ref`.
enum KnowledgeSchema {
    static let migrations: [[String]] = [
        [
            """
            CREATE TABLE vectors(kind TEXT NOT NULL, ref TEXT NOT NULL, model TEXT NOT NULL, dim INTEGER NOT NULL,
                                 vec BLOB NOT NULL, ts REAL NOT NULL DEFAULT 0, seq INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(kind, ref, model))
            """,
            "CREATE INDEX vectors_kind_seq ON vectors(kind, seq)",
            "CREATE VIRTUAL TABLE search USING fts5(text, kind UNINDEXED, ref UNINDEXED, ts UNINDEXED, tokenize='porter unicode61')",
            "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)",
            """
            CREATE TABLE packs(id TEXT PRIMARY KEY, title TEXT NOT NULL, articles INTEGER NOT NULL, passages INTEGER NOT NULL,
                               download_bytes INTEGER NOT NULL, installed_bytes INTEGER NOT NULL, data_date TEXT NOT NULL,
                               state TEXT NOT NULL, first_passage INTEGER NOT NULL, last_passage INTEGER NOT NULL,
                               first_article INTEGER NOT NULL, last_article INTEGER NOT NULL)
            """,
            """
            CREATE TABLE articles(num INTEGER PRIMARY KEY, pack TEXT NOT NULL, title TEXT NOT NULL, url TEXT NOT NULL, license TEXT NOT NULL,
                                  revision INTEGER NOT NULL, first_passage INTEGER NOT NULL, last_passage INTEGER NOT NULL)
            """,
            "CREATE INDEX articles_first ON articles(first_passage)",
        ],
    ]

    static let options = TimelineStoreOptions(excludedFromBackup: true, incrementalVacuum: true)

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("knowledge", isDirectory: true).appendingPathComponent("knowledge.sqlite")
    }
}

extension TimelineStore {
    /// The store of `knowledge.sqlite`: the same class as the conversation's, on its own file and schema.
    static func knowledge(url: URL = KnowledgeSchema.defaultURL) -> TimelineStore {
        TimelineStore(url: url, migrations: KnowledgeSchema.migrations, options: KnowledgeSchema.options)
    }

    /// Passages copied per transaction at install and removed per transaction at removal.
    static let knowledgeBatch: Int64 = 5_000

    // MARK: Packs

    func installedPacks() throws -> [InstalledKnowledgePack] {
        let s = try statement("""
            SELECT id, title, articles, passages, download_bytes, installed_bytes, data_date, state,
                   first_passage, last_passage, first_article, last_article FROM packs ORDER BY first_passage
            """)
        defer { sqlite3_reset(s) }
        var out: [InstalledKnowledgePack] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("read packs") }
            out.append(InstalledKnowledgePack(
                id: text(s, 0) ?? "", title: text(s, 1) ?? "", articles: Int(sqlite3_column_int64(s, 2)), passages: Int(sqlite3_column_int64(s, 3)),
                downloadBytes: sqlite3_column_int64(s, 4), installedBytes: sqlite3_column_int64(s, 5), dataDate: text(s, 6) ?? "", state: text(s, 7) ?? "",
                passageBlock: sqlite3_column_int64(s, 8)...max(sqlite3_column_int64(s, 8), sqlite3_column_int64(s, 9)),
                articleBlock: sqlite3_column_int64(s, 10)...max(sqlite3_column_int64(s, 10), sqlite3_column_int64(s, 11))))
        }
        return out
    }

    /// The blocks of numbers the packs that are ready own: the only rows a search looks at.
    func readyBlocks() throws -> (passages: [ClosedRange<Int64>], articles: [ClosedRange<Int64>]) {
        let ready = try installedPacks().filter(\.isReady)
        return (ready.map(\.passageBlock), ready.map(\.articleBlock))
    }

    /// Copies a pack file into the store and deletes the file (section 4, Install). The pack gets a block of passage numbers and a block of article
    /// numbers after the last ones in use; it is searched once its `packs` row says `ready`. A failure or a cancellation leaves nothing behind.
    /// - Parameter progress: called with the share of passages copied, 0...1.
    @discardableResult
    func installPack(file: URL, progress: (@Sendable (Double) -> Void)? = nil) throws -> InstalledKnowledgePack {
        let meta = try KnowledgePackMeta.read(file)
        try meta.validateForApp()
        if try installedPacks().contains(where: { $0.id == meta.id }) { throw KnowledgePackError.alreadyInstalled(meta.id) }
        let fileBytes = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
        let sizeBefore = fileSize()

        let attach = try statement("ATTACH DATABASE ? AS pack")
        bind(attach, 1, file.path)
        try step(attach)
        var attached = true
        func detach() { if attached { try? run("DETACH DATABASE pack"); attached = false } }
        defer { detach() }

        do {
            let counts = try packCounts()
            guard counts.passages == meta.passages, counts.articles == meta.articles, counts.passages > 0, counts.articles > 0 else {
                throw KnowledgePackError.corrupt("counts: meta \(meta.articles) articles, \(meta.passages) passages; file \(counts.articles), \(counts.passages)")
            }
            guard counts.passageIDs == (1...Int64(counts.passages)), counts.articleIDs == (1...Int64(counts.articles)) else {
                throw KnowledgePackError.corrupt("numbers are not 1...N")
            }
            let wrongSize = try scalarInt("SELECT (SELECT COUNT(*) FROM pack.passages WHERE vector IS NULL OR length(vector) != \(meta.vectorSize * 4)) + (SELECT COUNT(*) FROM pack.articles WHERE vector IS NULL OR length(vector) != \(meta.vectorSize * 4))")
            guard wrongSize == 0 else { throw KnowledgePackError.corrupt("\(wrongSize) vectors have the wrong size") }
        } catch let e as TimelineError {
            throw KnowledgePackError.corrupt(e.description)
        }

        let passageOffset = try scalarInt("SELECT COALESCE(MAX(last_passage), 0) FROM packs")
        let articleOffset = try scalarInt("SELECT COALESCE(MAX(last_article), 0) FROM packs")
        var pack = InstalledKnowledgePack(id: meta.id, title: meta.title, articles: meta.articles, passages: meta.passages, downloadBytes: fileBytes,
                                          installedBytes: 0, dataDate: meta.dataDate, state: "installing",
                                          passageBlock: (passageOffset + 1)...(passageOffset + Int64(meta.passages)),
                                          articleBlock: (articleOffset + 1)...(articleOffset + Int64(meta.articles)))
        try atomic { try putPackRow(pack) }

        do {
            let total = Int64(meta.passages)
            var from: Int64 = 1
            while from <= total {
                try Task.checkCancellation()
                let to = min(total, from + Self.knowledgeBatch - 1)
                try atomic { try copyPassages(from: from, to: to, offset: passageOffset, model: meta.modelName, dim: meta.vectorSize) }
                progress?(Double(to) / Double(total))
                from = to + 1
            }
            try atomic {
                try copyArticles(pack: meta.id, offset: articleOffset, passageOffset: passageOffset, model: meta.modelName, dim: meta.vectorSize)
                pack.state = "ready"
                pack.installedBytes = max(0, fileSize() - sizeBefore)
                try putPackRow(pack)
            }
        } catch {
            detach()
            try? removeRows(of: pack)
            throw error
        }
        detach()
        try? FileManager.default.removeItem(at: file)
        progress?(1)
        logger.info("[knowledge] installed \(meta.id) articles=\(meta.articles) passages=\(meta.passages) bytes=\(pack.installedBytes)")
        return pack
    }

    /// Removes a pack: it stops being searched at once, then its rows go and the freed pages go back to the phone (section 4, Remove).
    func removePack(id: String) throws {
        guard let pack = try installedPacks().first(where: { $0.id == id }) else { return }
        try removeRows(of: pack)
    }

    /// Finishes what a kill left half done: a pack that was not `ready` is taken out, as a removal would.
    func cleanUpInterruptedPacks() throws {
        for pack in try installedPacks() where !pack.isReady { try removeRows(of: pack) }
    }

    private func removeRows(of pack: InstalledKnowledgePack) throws {
        try atomic {
            let s = try statement("UPDATE packs SET state = 'removing' WHERE id = ?")
            bind(s, 1, pack.id)
            try step(s)
        }
        var from = pack.passageBlock.lowerBound
        while from <= pack.passageBlock.upperBound {
            let to = min(pack.passageBlock.upperBound, from + Self.knowledgeBatch * 4 - 1)
            try atomic {
                try deleteRange("DELETE FROM search WHERE rowid BETWEEN ? AND ?", from, to)
                try deleteRange("DELETE FROM vectors WHERE kind = 'passage' AND seq BETWEEN ? AND ?", from, to)
            }
            from = to + 1
        }
        try atomic {
            try deleteRange("DELETE FROM vectors WHERE kind = 'article' AND seq BETWEEN ? AND ?", pack.articleBlock.lowerBound, pack.articleBlock.upperBound)
            try deleteRange("DELETE FROM articles WHERE num BETWEEN ? AND ?", pack.articleBlock.lowerBound, pack.articleBlock.upperBound)
            let s = try statement("DELETE FROM packs WHERE id = ?")
            bind(s, 1, pack.id)
            try step(s)
        }
        try run("PRAGMA incremental_vacuum")
        checkpoint()
        logger.info("[knowledge] removed \(pack.id)")
    }

    /// The size of the database file in pages, in bytes.
    func fileSize() -> Int64 { Int64(pragmaInt("page_count") * pragmaInt("page_size")) }

    /// Bytes of freed pages the file still holds (0 once incremental vacuum has run).
    func freeBytes() -> Int64 { Int64(pragmaInt("freelist_count") * pragmaInt("page_size")) }

    /// 0 none, 1 full, 2 incremental.
    func autoVacuumMode() -> Int { pragmaInt("auto_vacuum") }

    private func pragmaInt(_ name: String) -> Int { (try? scalarInt("PRAGMA \(name)")).map(Int.init) ?? 0 }

    private func deleteRange(_ sql: String, _ a: Int64, _ b: Int64) throws {
        let s = try statement(sql)
        sqlite3_bind_int64(s, 1, a)
        sqlite3_bind_int64(s, 2, b)
        try step(s)
    }

    private func putPackRow(_ p: InstalledKnowledgePack) throws {
        let s = try statement("""
            INSERT OR REPLACE INTO packs(id, title, articles, passages, download_bytes, installed_bytes, data_date, state,
                                         first_passage, last_passage, first_article, last_article) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            """)
        bind(s, 1, p.id); bind(s, 2, p.title)
        sqlite3_bind_int64(s, 3, Int64(p.articles)); sqlite3_bind_int64(s, 4, Int64(p.passages))
        sqlite3_bind_int64(s, 5, p.downloadBytes); sqlite3_bind_int64(s, 6, p.installedBytes)
        bind(s, 7, p.dataDate); bind(s, 8, p.state)
        sqlite3_bind_int64(s, 9, p.passageBlock.lowerBound); sqlite3_bind_int64(s, 10, p.passageBlock.upperBound)
        sqlite3_bind_int64(s, 11, p.articleBlock.lowerBound); sqlite3_bind_int64(s, 12, p.articleBlock.upperBound)
        try step(s)
    }

    private func packCounts() throws -> (passages: Int, articles: Int, passageIDs: ClosedRange<Int64>, articleIDs: ClosedRange<Int64>) {
        let s = try statement("""
            SELECT (SELECT COUNT(*) FROM pack.passages), (SELECT COUNT(*) FROM pack.articles),
                   (SELECT COALESCE(MIN(id), 0) FROM pack.passages), (SELECT COALESCE(MAX(id), -1) FROM pack.passages),
                   (SELECT COALESCE(MIN(id), 0) FROM pack.articles), (SELECT COALESCE(MAX(id), -1) FROM pack.articles)
            """)
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw lastError("pack counts") }
        let pMax = sqlite3_column_int64(s, 3), aMax = sqlite3_column_int64(s, 5)
        return (Int(sqlite3_column_int64(s, 0)), Int(sqlite3_column_int64(s, 1)),
                sqlite3_column_int64(s, 2)...max(sqlite3_column_int64(s, 2), pMax), sqlite3_column_int64(s, 4)...max(sqlite3_column_int64(s, 4), aMax))
    }

    private func scalarInt(_ sql: String) throws -> Int64 {
        let s = try statement(sql)
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw lastError("scalar") }
        return sqlite3_column_int64(s, 0)
    }

    private func copyPassages(from: Int64, to: Int64, offset: Int64, model: String, dim: Int) throws {
        let text = try statement("""
            INSERT INTO search(rowid, text, kind, ref, ts) SELECT id + ?1, text, 'passage', CAST(id + ?1 AS TEXT), 0 FROM pack.passages WHERE id BETWEEN ?2 AND ?3
            """)
        sqlite3_bind_int64(text, 1, offset); sqlite3_bind_int64(text, 2, from); sqlite3_bind_int64(text, 3, to)
        try step(text)
        let vec = try statement("""
            INSERT INTO vectors(kind, ref, model, dim, vec, ts, seq) SELECT 'passage', CAST(id + ?1 AS TEXT), ?4, ?5, vector, 0, id + ?1
            FROM pack.passages WHERE id BETWEEN ?2 AND ?3
            """)
        sqlite3_bind_int64(vec, 1, offset); sqlite3_bind_int64(vec, 2, from); sqlite3_bind_int64(vec, 3, to)
        bind(vec, 4, model); sqlite3_bind_int64(vec, 5, Int64(dim))
        try step(vec)
    }

    private func copyArticles(pack: String, offset: Int64, passageOffset: Int64, model: String, dim: Int) throws {
        let a = try statement("""
            INSERT INTO articles(num, pack, title, url, license, revision, first_passage, last_passage)
            SELECT id + ?1, ?2, title, url, license, revision, first_passage + ?3, last_passage + ?3 FROM pack.articles
            """)
        sqlite3_bind_int64(a, 1, offset); bind(a, 2, pack); sqlite3_bind_int64(a, 3, passageOffset)
        try step(a)
        let v = try statement("""
            INSERT INTO vectors(kind, ref, model, dim, vec, ts, seq) SELECT 'article', CAST(id + ?1 AS TEXT), ?2, ?3, vector, 0, id + ?1 FROM pack.articles
            """)
        sqlite3_bind_int64(v, 1, offset); bind(v, 2, model); sqlite3_bind_int64(v, 3, Int64(dim))
        try step(v)
    }

    // MARK: Reading results

    /// The number of the article a passage belongs to, nil when no article row holds it.
    func articleNumber(ofPassage n: Int64) throws -> Int64? {
        let s = try statement("SELECT num FROM articles WHERE first_passage <= ?1 AND last_passage >= ?1 ORDER BY first_passage DESC LIMIT 1")
        defer { sqlite3_reset(s) }
        sqlite3_bind_int64(s, 1, n)
        guard sqlite3_step(s) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(s, 0)
    }

    /// The passage numbers of articles, as one range each.
    func passageRanges(ofArticles nums: [Int64]) throws -> [ClosedRange<Int64>] {
        var out: [ClosedRange<Int64>] = []
        for n in nums {
            let s = try statement("SELECT first_passage, last_passage FROM articles WHERE num = ?")
            defer { sqlite3_reset(s) }
            sqlite3_bind_int64(s, 1, n)
            if sqlite3_step(s) == SQLITE_ROW { out.append(sqlite3_column_int64(s, 0)...sqlite3_column_int64(s, 1)) }
        }
        return out
    }

    /// A passage's text and the title of its article.
    func passage(_ n: Int64) throws -> (title: String, text: String)? {
        let s = try statement("""
            SELECT (SELECT title FROM articles WHERE first_passage <= ?1 AND last_passage >= ?1 ORDER BY first_passage DESC LIMIT 1),
                   (SELECT text FROM search WHERE rowid = ?1)
            """)
        defer { sqlite3_reset(s) }
        sqlite3_bind_int64(s, 1, n)
        guard sqlite3_step(s) == SQLITE_ROW, let title = text(s, 0), let body = text(s, 1) else { return nil }
        return (title, body)
    }

    /// Source link, licence and revision of an article (the credit the Settings screen shows).
    func articleCredit(num: Int64) throws -> (title: String, url: String, license: String, revision: Int64)? {
        let s = try statement("SELECT title, url, license, revision FROM articles WHERE num = ?")
        defer { sqlite3_reset(s) }
        sqlite3_bind_int64(s, 1, num)
        guard sqlite3_step(s) == SQLITE_ROW else { return nil }
        return (text(s, 0) ?? "", text(s, 1) ?? "", text(s, 2) ?? "", sqlite3_column_int64(s, 3))
    }
}
