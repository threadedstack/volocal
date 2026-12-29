import Foundation
import SQLite3

/// Notes, summaries and facts in the timeline store (context plan 4.2 and 4.8). They live in the `summaries` and `facts` tables of the one
/// database, so they survive a restart and Reset chat (which only writes a marker row) and go with Erase memory. Each is indexed for full-text
/// search in the same transaction that writes it (`kind` = note / summary / fact), and gets its search vector in a break (`entriesWithoutVector`).
extension TimelineStore {
    // MARK: Notes and summaries

    /// Saves a note or summary. Write-once: an entry of the same level that starts at the same row is not written again (a retried job never
    /// duplicates). Returns whether it was written.
    @discardableResult
    func putEntry(_ e: MemoryEntry) throws -> Bool {
        try atomic { try insertEntry(e) }
    }

    /// A note and the facts of its job in one transaction: either both are saved or neither. Returns whether the note was written and the
    /// facts that were new (a line whose key matches a stored fact, or an earlier line of the call, is dropped).
    func putNote(_ e: MemoryEntry, facts lines: [(text: String, sourceSeq: Int64, ts: Date)]) throws -> (written: Bool, facts: [MemoryFact]) {
        try atomic {
            guard try insertEntry(e) else { return (false, []) }
            return (true, try insertFacts(lines))
        }
    }

    private func insertEntry(_ e: MemoryEntry) throws -> Bool {
        let dup = try statement("SELECT 1 FROM summaries WHERE level = ? AND first_seq = ? LIMIT 1")
        sqlite3_bind_int64(dup, 1, Int64(e.level.rawValue))
        sqlite3_bind_int64(dup, 2, e.firstSeq)
        let exists = sqlite3_step(dup) == SQLITE_ROW
        sqlite3_reset(dup)
        if exists { return false }
        let s = try statement("""
            INSERT INTO summaries(id, level, start_ts, end_ts, first_seq, last_seq, text, model, source_level) VALUES(?,?,?,?,?,?,?,?,?)
            """)
        bind(s, 1, e.id.uuidString)
        sqlite3_bind_int64(s, 2, Int64(e.level.rawValue))
        sqlite3_bind_double(s, 3, e.startTs.timeIntervalSince1970)
        sqlite3_bind_double(s, 4, e.endTs.timeIntervalSince1970)
        sqlite3_bind_int64(s, 5, e.firstSeq)
        sqlite3_bind_int64(s, 6, e.lastSeq)
        bind(s, 7, e.text)
        bind(s, 8, e.model)
        sqlite3_bind_int64(s, 9, Int64(e.sourceLevel))
        try step(s)
        let f = try statement("INSERT INTO search(text, kind, ref, ts) VALUES(?, ?, ?, ?)")
        bind(f, 1, e.text)
        bind(f, 2, e.level == .note ? "note" : "summary")
        bind(f, 3, e.id.uuidString)
        sqlite3_bind_double(f, 4, e.endTs.timeIntervalSince1970)
        try step(f)
        return true
    }

    /// Every entry, oldest first (by first row, then level).
    func entries() throws -> [MemoryEntry] {
        let s = try statement("""
            SELECT id, level, start_ts, end_ts, first_seq, last_seq, text, model, source_level FROM summaries ORDER BY first_seq, level
            """)
        defer { sqlite3_reset(s) }
        return try readEntries(s)
    }

    private func readEntries(_ s: OpaquePointer) throws -> [MemoryEntry] {
        var out: [MemoryEntry] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("read entries") }
            guard let id = UUID(uuidString: text(s, 0) ?? ""), let lv = MemoryEntry.Level(rawValue: Int(sqlite3_column_int64(s, 1))) else { continue }
            out.append(MemoryEntry(id: id, level: lv, startTs: Date(timeIntervalSince1970: sqlite3_column_double(s, 2)),
                                   endTs: Date(timeIntervalSince1970: sqlite3_column_double(s, 3)),
                                   firstSeq: sqlite3_column_int64(s, 4), lastSeq: sqlite3_column_int64(s, 5),
                                   text: text(s, 6) ?? "", model: text(s, 7), sourceLevel: Int(sqlite3_column_int64(s, 8))))
        }
        return out
    }

    /// One entry by id (a search hit).
    func entry(id: UUID) throws -> MemoryEntry? {
        let s = try statement("""
            SELECT id, level, start_ts, end_ts, first_seq, last_seq, text, model, source_level FROM summaries WHERE id = ?
            """)
        defer { sqlite3_reset(s) }
        bind(s, 1, id.uuidString)
        return try readEntries(s).first
    }

    /// The last row covered by a note, 0 when there is none: the turns after it still wait for one (4.3).
    func lastNotedSeq() throws -> Int64 {
        let s = try statement("SELECT COALESCE(MAX(last_seq), 0) FROM summaries WHERE level = 1")
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { throw lastError("lastNotedSeq") }
        return sqlite3_column_int64(s, 0)
    }

    // MARK: What the scheduled summaries read (T05)

    /// The date of the first saved turn: the roll-up periods are counted from it (4.3). nil with no turn.
    func firstTurnDate() throws -> Date? {
        let s = try statement("SELECT MIN(ts) FROM turns WHERE role != 'reset'")
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(s, 0))
    }

    /// The date of the first turn after the last note that has no note yet, nil when every turn has one: a day or period is summarised only
    /// when no turn of it still waits for its note.
    func firstUnnotedDate() throws -> Date? {
        let s = try statement("""
            SELECT MIN(ts) FROM turns WHERE role != 'reset' AND seq > (SELECT COALESCE(MAX(last_seq), 0) FROM summaries WHERE level = 1)
            """)
        defer { sqlite3_reset(s) }
        guard sqlite3_step(s) == SQLITE_ROW, sqlite3_column_type(s, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: sqlite3_column_double(s, 0))
    }

    /// The route (`local` / `remote`) of the newest reply at or before row `seq`: the model that answered a span writes its summary (4.3).
    func replyRoute(atOrBefore seq: Int64) throws -> String? {
        let s = try statement("SELECT meta FROM turns WHERE role = 'assistant' AND seq <= ? ORDER BY seq DESC LIMIT 1")
        defer { sqlite3_reset(s) }
        sqlite3_bind_int64(s, 1, seq)
        guard sqlite3_step(s) == SQLITE_ROW, let json = text(s, 0), let data = json.data(using: .utf8) else { return nil }
        return (try? JSONDecoder().decode(TurnMeta.self, from: data))?.route
    }

    // MARK: Facts

    /// Saves facts from one note job. Returns the facts that were new.
    @discardableResult
    func putFacts(_ lines: [(text: String, sourceSeq: Int64, ts: Date)]) throws -> [MemoryFact] {
        try atomic { try insertFacts(lines) }
    }

    private func insertFacts(_ lines: [(text: String, sourceSeq: Int64, ts: Date)]) throws -> [MemoryFact] {
        var known = Set(try facts().map { MemoryFact.key($0.text) })
        var added: [MemoryFact] = []
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = MemoryFact.key(text)
            guard !key.isEmpty, known.insert(key).inserted else { continue }
            added.append(MemoryFact(id: UUID(), text: text, sourceSeq: line.sourceSeq, ts: line.ts))
        }
        for f in added {
            let st = try statement("INSERT INTO facts(id, text, source_seq, ts) VALUES(?,?,?,?)")
            bind(st, 1, f.id.uuidString)
            bind(st, 2, f.text)
            sqlite3_bind_int64(st, 3, f.sourceSeq)
            sqlite3_bind_double(st, 4, f.ts.timeIntervalSince1970)
            try step(st)
            let ix = try statement("INSERT INTO search(text, kind, ref, ts) VALUES(?, 'fact', ?, ?)")
            bind(ix, 1, f.text)
            bind(ix, 2, f.id.uuidString)
            sqlite3_bind_double(ix, 3, f.ts.timeIntervalSince1970)
            try step(ix)
        }
        return added
    }

    /// Every stored fact, oldest first.
    func facts() throws -> [MemoryFact] {
        let s = try statement("SELECT id, text, source_seq, ts FROM facts ORDER BY ts, source_seq, rowid")
        defer { sqlite3_reset(s) }
        var out: [MemoryFact] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("read facts") }
            guard let id = UUID(uuidString: text(s, 0) ?? "") else { continue }
            out.append(MemoryFact(id: id, text: text(s, 1) ?? "", sourceSeq: sqlite3_column_int64(s, 2),
                                  ts: Date(timeIntervalSince1970: sqlite3_column_double(s, 3))))
        }
        return out
    }

    // MARK: Vectors of notes, summaries and facts

    /// A note, summary or fact that has no vector of `model` yet.
    struct EntryToEmbed: Equatable, Sendable {
        var kind: String
        var ref: String
        var text: String
        var ts: Date
        var seq: Int64
    }

    /// Entries (notes, summaries, then facts) that have no vector of `model`, oldest first.
    func entriesWithoutVector(model: String, limit: Int) throws -> [EntryToEmbed] {
        let s = try statement("""
            SELECT kind, ref, text, ts, seq FROM (
                SELECT CASE WHEN level = 1 THEN 'note' ELSE 'summary' END AS kind, id AS ref, text, end_ts AS ts, last_seq AS seq FROM summaries
                UNION ALL
                SELECT 'fact', id, text, ts, source_seq FROM facts
            ) e
            WHERE words(text) > 0 AND NOT EXISTS (SELECT 1 FROM vectors v WHERE v.kind = e.kind AND v.ref = e.ref AND v.model = ?)
            ORDER BY ts, seq LIMIT ?
            """)
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        sqlite3_bind_int64(s, 2, Int64(limit))
        var out: [EntryToEmbed] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("entries without vector") }
            out.append(EntryToEmbed(kind: text(s, 0) ?? "", ref: text(s, 1) ?? "", text: text(s, 2) ?? "",
                                    ts: Date(timeIntervalSince1970: sqlite3_column_double(s, 3)), seq: sqlite3_column_int64(s, 4)))
        }
        return out
    }

    /// The search vector of a note, summary or fact. One that was erased in the meantime gets none.
    func putEntryVector(_ e: EntryToEmbed, model: String, vector: [Float]) throws {
        let table = e.kind == "fact" ? "facts" : "summaries"
        let exists = try statement("SELECT 1 FROM \(table) WHERE id = ?")
        bind(exists, 1, e.ref)
        let there = sqlite3_step(exists) == SQLITE_ROW
        sqlite3_reset(exists)
        guard there else { return }
        try putVector(kind: e.kind, ref: e.ref, model: model, vector: vector, ts: e.ts, seq: e.seq)
    }

    /// Notes, summaries and facts without a vector of `model`.
    func entryVectorBacklog(model: String) -> Int {
        (try? entriesWithoutVector(model: model, limit: Int.max).count) ?? 0
    }

    // MARK: Per-model measurements of the note job

    /// A value of the `meta` table.
    func metaValue(_ key: String) -> String? {
        guard let s = try? statement("SELECT value FROM meta WHERE key = ?") else { return nil }
        defer { sqlite3_reset(s) }
        bind(s, 1, key)
        return sqlite3_step(s) == SQLITE_ROW ? text(s, 0) : nil
    }

    func setMetaValue(_ key: String, _ value: String) throws {
        let s = try statement("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)")
        bind(s, 1, key); bind(s, 2, value)
        try step(s)
    }
}
