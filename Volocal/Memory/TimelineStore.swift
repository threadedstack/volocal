import Foundation
import SQLite3

private let logger = VLog.logger("timeline")
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Schema of the timeline database, one list of statements per version (`PRAGMA user_version`). Only ever appended to.
enum TimelineSchema {
    static let migrations: [[String]] = [
        [
            """
            CREATE TABLE turns(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, ts REAL NOT NULL,
                               role TEXT NOT NULL, text TEXT NOT NULL, raw TEXT, meta TEXT)
            """,
            "CREATE INDEX turns_ts ON turns(ts)",
            "CREATE INDEX turns_reset ON turns(seq) WHERE role = 'reset'",
            """
            CREATE TABLE summaries(id TEXT PRIMARY KEY, level INTEGER NOT NULL, start_ts REAL NOT NULL, end_ts REAL NOT NULL,
                                   first_seq INTEGER NOT NULL, last_seq INTEGER NOT NULL, text TEXT NOT NULL, model TEXT,
                                   source_level INTEGER NOT NULL)
            """,
            "CREATE INDEX summaries_span ON summaries(level, first_seq)",
            "CREATE TABLE facts(id TEXT PRIMARY KEY, text TEXT NOT NULL, source_seq INTEGER NOT NULL, ts REAL NOT NULL)",
            """
            CREATE TABLE vectors(kind TEXT NOT NULL, ref TEXT NOT NULL, model TEXT NOT NULL, dim INTEGER NOT NULL,
                                 vec BLOB NOT NULL, PRIMARY KEY(kind, ref, model))
            """,
            "CREATE VIRTUAL TABLE search USING fts5(text, kind UNINDEXED, ref UNINDEXED, ts UNINDEXED, tokenize='porter unicode61')",
            "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)",
        ],
        // 2: a vector carries the date and row number of what it belongs to, so the scan filters without a join.
        [
            "ALTER TABLE vectors ADD COLUMN ts REAL NOT NULL DEFAULT 0",
            "ALTER TABLE vectors ADD COLUMN seq INTEGER NOT NULL DEFAULT 0",
            """
            UPDATE vectors SET seq = CAST(ref AS INTEGER),
                               ts = COALESCE((SELECT t.ts FROM turns t WHERE t.seq = CAST(vectors.ref AS INTEGER)), 0)
            WHERE kind = 'turn'
            """,
        ],
    ]

    static let tables = ["turns", "summaries", "facts", "vectors", "search", "meta"]
}

/// What a store file is opened with beyond the conversation's defaults (the knowledge file, `KnowledgeSchema`).
struct TimelineStoreOptions: Sendable {
    /// The file and its directory are left out of the device backup.
    var excludedFromBackup = false
    /// The file is created with incremental vacuum, so freed pages can be released without rewriting the file.
    var incrementalVacuum = false
}

/// The saved conversation (context plan 4.8): one SQLite database, one never-ending timeline. Every access goes
/// through this actor, so no SQL runs on the main thread.
actor TimelineStore {
    /// The running vector sum of each search model's stored turn vectors (context plan 4.10), see `hubSum`.
    var hubCache: [String: HubSum] = [:]
    /// The models whose running sum was checked against the stored vectors in this process (see `hubSum`).
    var hubChecked = Set<String>()
    /// True inside `atomic`: a row write and its hub sum share one transaction.
    var inTransaction = false
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("timeline", isDirectory: true).appendingPathComponent("timeline.sqlite")
    }

    let url: URL
    private let migrations: [[String]]
    private let options: TimelineStoreOptions
    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL = TimelineStore.defaultURL, migrations: [[String]] = TimelineSchema.migrations,
         options: TimelineStoreOptions = TimelineStoreOptions()) {
        self.url = url
        self.migrations = migrations
        self.options = options
    }

    var isOpen: Bool { db != nil }

    // MARK: Open / close

    /// Opens (creating and migrating as needed). Safe to call again.
    func open() throws {
        guard db == nil else { return }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            let why = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            sqlite3_close(handle)
            throw TimelineError("open failed: \(why)")
        }
        db = handle
        sqlite3_busy_timeout(handle, 2000)
        // words(text): the number of whitespace-separated words; a turn with none has nothing to embed.
        sqlite3_create_function(handle, "words", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { ctx, _, argv in
            guard let c = argv?[0].flatMap({ sqlite3_value_text($0) }) else { return sqlite3_result_int64(ctx, 0) }
            sqlite3_result_int64(ctx, Int64(EmbeddingJob.wordCount(String(cString: c))))
        }, nil, nil)
        do {
            if options.incrementalVacuum { try run("PRAGMA auto_vacuum=INCREMENTAL") }   // only takes hold before the first table exists
            try run("PRAGMA journal_mode=WAL")
            try run("PRAGMA synchronous=NORMAL")
            try migrate()
        } catch {
            close()
            throw error
        }
        applyFileAttributes()
        logger.info("[timeline] open version=\(self.userVersion()) sqlite=\(self.sqliteVersion()) turns=\(self.count("turns"))")
    }

    func close() {
        for s in statements.values { sqlite3_finalize(s) }
        statements = [:]
        if let db { sqlite3_close(db) }
        db = nil
    }

    /// The history is user data: readable after the first unlock, and part of the device backup (unless `options` leave it out).
    private func applyFileAttributes() {
        let fm = FileManager.default
        var dir = url.deletingLastPathComponent()
        var values = URLResourceValues(); values.isExcludedFromBackup = options.excludedFromBackup
        try? dir.setResourceValues(values)
        for path in [dir.path, url.path, url.path + "-wal", url.path + "-shm"] where fm.fileExists(atPath: path) {
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        }
    }

    private func migrate() throws {
        let from = userVersion()
        guard from < migrations.count else { return }
        for v in from..<migrations.count {
            try run("BEGIN")
            do {
                for sql in migrations[v] { try run(sql) }
                try run("PRAGMA user_version=\(v + 1)")
                try run("COMMIT")
            } catch {
                try? run("ROLLBACK")
                throw error
            }
        }
        logger.info("[timeline] migrated from=\(from) to=\(self.migrations.count)")
    }

    // MARK: Turns

    /// Saves one row. `seq` is given by the single writer (`TimelineRecorder`), which numbers rows without waiting
    /// for the database. Text rows are indexed for full-text search in the same transaction.
    func append(_ t: TimelineTurn) throws {
        try transaction { try $0.insert(t) }
    }

    /// The statements of `append`, for a caller that already holds a transaction.
    func insert(_ t: TimelineTurn) throws {
        let s = try statement("INSERT INTO turns(seq, id, ts, role, text, raw, meta) VALUES(?,?,?,?,?,?,?)")
        sqlite3_bind_int64(s, 1, t.seq)
        bind(s, 2, t.id.uuidString)
        sqlite3_bind_double(s, 3, t.ts.timeIntervalSince1970)
        bind(s, 4, t.role.rawValue)
        bind(s, 5, t.text)
        bind(s, 6, t.raw)
        bind(s, 7, t.meta.isEmpty ? nil : String(data: (try? JSONEncoder().encode(t.meta)) ?? Data(), encoding: .utf8))
        try step(s)
        if t.role == .user || t.role == .assistant, !t.text.isEmpty {   // tool results and markers are not searched
            let f = try statement("INSERT INTO search(text, kind, ref, ts) VALUES(?, 'turn', ?, ?)")
            bind(f, 1, t.text)
            bind(f, 2, String(t.seq))
            sqlite3_bind_double(f, 3, t.ts.timeIntervalSince1970)
            try step(f)
        }
    }

    /// Records the lines recalled for a user utterance in its `meta` (JSON, so the token count written after the row stays).
    func setRecall(seq: Int64, block: String) throws {
        let s = try statement("UPDATE turns SET meta = json_set(COALESCE(meta, '{}'), '$.recall', ?) WHERE seq = ?")
        bind(s, 1, block)
        sqlite3_bind_int64(s, 2, seq)
        try step(s)
    }

    /// Records the topic rules put in front of a user utterance in its `meta`, so a restored window renders the same prompt.
    func setRules(seq: Int64, block: String) throws {
        let s = try statement("UPDATE turns SET meta = json_set(COALESCE(meta, '{}'), '$.rules', ?) WHERE seq = ?")
        bind(s, 1, block)
        sqlite3_bind_int64(s, 2, seq)
        try step(s)
    }

    /// Records the token count of a row's text in its `meta` (JSON, so every other field stays as it is).
    func setTokens(seq: Int64, tokens: Int, tokenizer: String) throws {
        let s = try statement("UPDATE turns SET meta = json_set(COALESCE(meta, '{}'), '$.tokens', ?, '$.tokenizer', ?) WHERE seq = ?")
        sqlite3_bind_int64(s, 1, Int64(tokens))
        bind(s, 2, tokenizer)
        sqlite3_bind_int64(s, 3, seq)
        try step(s)
    }

    /// The highest row number ever used (0 for an empty timeline).
    func lastSeq() throws -> Int64 {
        let s = try statement("SELECT COALESCE(MAX(seq), 0) FROM turns")
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw lastError("lastSeq") }
        return sqlite3_column_int64(s, 0)
    }

    /// The newest `limit` rows after the last reset marker, oldest first: what the live window is restored from.
    func turnsAfterLastReset(limit: Int) throws -> [TimelineTurn] {
        let s = try statement("""
            SELECT seq, id, ts, role, text, raw, meta FROM turns
            WHERE seq > COALESCE((SELECT MAX(seq) FROM turns WHERE role = 'reset'), 0)
            ORDER BY seq DESC LIMIT ?
            """)
        sqlite3_bind_int64(s, 1, Int64(limit))
        return try readTurns(s).reversed()
    }

    /// Rows in order from `fromSeq` (inclusive), every role.
    func turns(fromSeq: Int64 = 0, limit: Int = 1000) throws -> [TimelineTurn] {
        let s = try statement("SELECT seq, id, ts, role, text, raw, meta FROM turns WHERE seq >= ? ORDER BY seq LIMIT ?")
        sqlite3_bind_int64(s, 1, fromSeq)
        sqlite3_bind_int64(s, 2, Int64(limit))
        return try readTurns(s)
    }

    /// The newest `limit` rows, oldest first.
    func lastTurns(limit: Int) throws -> [TimelineTurn] {
        let s = try statement("SELECT seq, id, ts, role, text, raw, meta FROM turns ORDER BY seq DESC LIMIT ?")
        sqlite3_bind_int64(s, 1, Int64(limit))
        return try readTurns(s).reversed()
    }

    func readTurns(_ s: OpaquePointer) throws -> [TimelineTurn] {
        defer { sqlite3_reset(s) }
        var out: [TimelineTurn] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("read turns") }
            guard let id = UUID(uuidString: text(s, 1) ?? ""), let role = TimelineTurn.Role(rawValue: text(s, 3) ?? "") else { continue }
            let meta = text(s, 6).flatMap { try? JSONDecoder().decode(TurnMeta.self, from: Data($0.utf8)) } ?? TurnMeta()
            out.append(TimelineTurn(seq: sqlite3_column_int64(s, 0), id: id, ts: Date(timeIntervalSince1970: sqlite3_column_double(s, 2)),
                                    role: role, text: text(s, 4) ?? "", raw: text(s, 5), meta: meta))
        }
        return out
    }

    // MARK: Vectors

    /// Saves one embedding (`kind` = turn / note / summary / fact, `ref` = its seq or id), replacing an older one.
    func putVector(kind: String, ref: String, model: String, vector: [Float], ts: Date, seq: Int64) throws {
        try atomic { try putVectorRow(kind: kind, ref: ref, model: model, vector: vector, ts: ts, seq: seq) }
    }

    private func putVectorRow(kind: String, ref: String, model: String, vector: [Float], ts: Date, seq: Int64) throws {
        let old = kind == "turn" ? try self.vector(kind: kind, ref: ref, model: model) : nil
        let s = try statement("INSERT OR REPLACE INTO vectors(kind, ref, model, dim, vec, ts, seq) VALUES(?,?,?,?,?,?,?)")
        bind(s, 1, kind)
        bind(s, 2, ref)
        bind(s, 3, model)
        sqlite3_bind_int64(s, 4, Int64(vector.count))
        vector.withUnsafeBytes { _ = sqlite3_bind_blob(s, 5, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_double(s, 6, ts.timeIntervalSince1970)
        sqlite3_bind_int64(s, 7, seq)
        try step(s)
        if kind == "turn" { try hubAdjust(model: model, removing: old, adding: vector) }
    }

    /// The search vector of a saved turn. A turn erased in the meantime gets none, so a vector never outlives its row.
    func putVector(of turn: TimelineTurn, model: String, vector: [Float]) throws {
        try atomic { try putTurnVector(of: turn, model: model, vector: vector) }
    }

    private func putTurnVector(of turn: TimelineTurn, model: String, vector: [Float]) throws {
        let s = try statement("""
            INSERT OR REPLACE INTO vectors(kind, ref, model, dim, vec, ts, seq)
            SELECT 'turn', ?, ?, ?, ?, ?, ? WHERE EXISTS (SELECT 1 FROM turns WHERE seq = ? AND id = ?)
            """)
        bind(s, 1, String(turn.seq))
        bind(s, 2, model)
        sqlite3_bind_int64(s, 3, Int64(vector.count))
        vector.withUnsafeBytes { _ = sqlite3_bind_blob(s, 4, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
        sqlite3_bind_double(s, 5, turn.ts.timeIntervalSince1970)
        sqlite3_bind_int64(s, 6, turn.seq)
        sqlite3_bind_int64(s, 7, turn.seq)
        bind(s, 8, turn.id.uuidString)
        let old = try self.vector(kind: "turn", ref: String(turn.seq), model: model)
        try step(s)
        if sqlite3_changes(db) > 0 { try hubAdjust(model: model, removing: old, adding: vector) }
    }

    /// Removes the vector of one saved turn (its hub contribution is taken out of the running sum).
    func deleteVector(seq: Int64, model: String) throws {
        try atomic { try deleteVectorRow(seq: seq, model: model) }
    }

    private func deleteVectorRow(seq: Int64, model: String) throws {
        let old = try vector(kind: "turn", ref: String(seq), model: model)
        let s = try statement("DELETE FROM vectors WHERE kind = 'turn' AND ref = ? AND model = ?")
        bind(s, 1, String(seq)); bind(s, 2, model)
        try step(s)
        if old != nil { try hubAdjust(model: model, removing: old, adding: nil) }
    }

    /// Runs `body` in one transaction (bulk writes).
    func transaction(_ body: (isolated TimelineStore) throws -> Void) throws {
        try atomic { try body(self) }
    }

    /// Runs `body` in one transaction, or inside the one already open. A rollback also drops the cached hub sums, which the failed writes had
    /// already changed in memory: the next read takes the committed ones from `meta`.
    func atomic<T>(_ body: () throws -> T) throws -> T {
        if inTransaction { return try body() }
        try run("BEGIN")
        inTransaction = true
        do {
            let r = try body()
            try run("COMMIT")
            inTransaction = false
            return r
        } catch {
            hubCache = [:]
            try? run("ROLLBACK")
            inTransaction = false
            throw error
        }
    }

    // MARK: Erase, stats, maintenance

    /// Erase memory: every saved turn, note, summary, fact and vector, then the file is compacted.
    func erase() throws {
        try run("BEGIN")
        do {
            for t in TimelineSchema.tables { try run("DELETE FROM \(t)") }
            try run("DELETE FROM sqlite_sequence")
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        hubCache = [:]   // the sums were rows of `meta`: gone with them
        hubChecked = []
        try run("VACUUM")
        checkpoint()
        logger.info("[timeline] erased")
    }

    /// Moves the write-ahead log into the database file (called when the app goes to the background).
    func checkpoint() {
        guard let db else { return }
        sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
    }

    func stats() -> TimelineStats {
        guard db != nil else { return TimelineStats() }
        var st = TimelineStats()
        st.turns = scalar("SELECT COUNT(*) FROM turns WHERE role != 'reset'")
        if st.turns > 0, let first = scalarDouble("SELECT MIN(ts) FROM turns WHERE role != 'reset'") { st.firstTurn = Date(timeIntervalSince1970: first) }
        st.notes = scalar("SELECT COUNT(*) FROM summaries WHERE level = 1")
        st.summaries = scalar("SELECT COUNT(*) FROM summaries WHERE level > 1")
        st.facts = count("facts")
        st.vectors = count("vectors")
        for path in [url.path, url.path + "-wal"] {
            st.bytesOnDisk += ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        return st
    }

    func count(_ table: String) -> Int { scalar("SELECT COUNT(*) FROM \(table)") }
    func userVersion() -> Int { scalar("PRAGMA user_version") }
    func sqliteVersion() -> String { String(cString: sqlite3_libversion()) }
    /// True when the full-text index answers a query (FTS5 is compiled into the system SQLite).
    func hasFTS5() -> Bool { (try? ftsMatchCount("probe")) != nil }
    /// Rows of the full-text index matching an FTS5 query (store tests; ranked search is `TimelineSearch`).
    func ftsMatchCount(_ query: String) throws -> Int {
        let s = try statement("SELECT COUNT(*) FROM search WHERE search MATCH ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, query)
        guard sqlite3_step(s) == SQLITE_ROW else { throw lastError("fts") }
        return Int(sqlite3_column_int64(s, 0))
    }

    // MARK: SQLite plumbing

    /// Runs statements that take no parameters and return no rows (fixed SQL only, never user text).
    func run(_ sql: String) throws {
        guard let db else { throw TimelineError("timeline is not open") }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        guard rc == SQLITE_OK else {
            let why = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw TimelineError("\(why) [\(sql.prefix(60))]")
        }
    }

    /// A cached prepared statement, reset and with its bindings cleared.
    func statement(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw TimelineError("timeline is not open") }
        if let s = statements[sql] {
            sqlite3_reset(s)
            sqlite3_clear_bindings(s)
            return s
        }
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw lastError("prepare") }
        statements[sql] = s
        return s
    }

    func bind(_ s: OpaquePointer, _ i: Int32, _ v: String?) {
        if let v { sqlite3_bind_text(s, i, v, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(s, i) }
    }

    func step(_ s: OpaquePointer) throws {
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_DONE else { throw lastError("step") }
    }

    func text(_ s: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_text(s, i).map { String(cString: $0) }
    }

    func lastError(_ what: String) -> TimelineError {
        TimelineError("\(what): \(db.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")")
    }

    private func scalar(_ sql: String) -> Int {
        guard let s = try? statement(sql) else { return 0 }
        defer { sqlite3_reset(s) }
        return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
    }

    private func scalarDouble(_ sql: String) -> Double? {
        guard let s = try? statement(sql) else { return nil }
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(s, 0)
    }
}
