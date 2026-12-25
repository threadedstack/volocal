import Accelerate
import Foundation
import SQLite3

private let logger = VLog.logger("timeline")

/// Builds the FTS5 query for a piece of user text (context plan 4.9). Only letters and digits of the input reach
/// the query, each term quoted, so nothing the user says can act as query syntax.
enum SearchQuery {
    static let stopWords: Set<String> = [
        "a", "about", "after", "again", "all", "also", "am", "an", "and", "any", "are", "as", "at", "be", "because", "been",
        "before", "being", "but", "by", "can", "could", "did", "do", "does", "doing", "don", "for", "from", "had", "has",
        "have", "having", "he", "her", "here", "hers", "him", "his", "how", "i", "if", "in", "into", "is", "it", "its",
        "just", "ll", "me", "more", "most", "my", "no", "not", "now", "of", "on", "once", "only", "or", "other", "our",
        "out", "over", "own", "re", "s", "same", "she", "should", "so", "some", "such", "t", "than", "that", "the",
        "their", "them", "then", "there", "these", "they", "this", "those", "to", "too", "under", "until", "up", "ve",
        "very", "was", "we", "were", "what", "when", "where", "which", "while", "who", "whom", "why", "will", "with",
        "would", "you", "your", "yours", "tell", "know", "remember", "say", "said", "please",
    ]

    /// The search terms of `text`: lowercased words and numbers, stop words removed, in order, without repeats.
    static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) && seen.insert($0).inserted }
    }

    /// `"dana" OR "wedding" OR "jun"*`: every term quoted, joined with OR, prefix match on the last one. Nil when the
    /// text has no search term.
    static func fts(_ text: String) -> String? {
        let t = terms(text).prefix(24)
        guard let last = t.last else { return nil }
        return (t.dropLast().map { "\"\($0)\"" } + ["\"\(last)\"*"]).joined(separator: " OR ")
    }
}

/// One search result (context plan 4.9).
struct MemoryHit: Equatable, Sendable {
    /// The saved turn that matched.
    var turn: TimelineTurn
    /// The other half of its exchange: the reply to a user turn, the question before a reply.
    var neighbour: TimelineTurn?
    /// Fused score (reciprocal rank, k = 60).
    var score: Double
    /// Rank in the full-text branch (1 = best), nil = not in its top list.
    var textRank: Int?
    /// Rank in the embedding branch, and the cosine similarity to the query.
    var vectorRank: Int?
    var cosine: Float?
}

struct SearchOutcome: Sendable {
    var hits: [MemoryHit] = []
    /// False = the full-text branch answered alone (no embedding model loaded, or no vectors).
    var usedVectors = false
    /// Set when the search itself failed (the store could not be read): `hits` is then empty because of the failure, not because nothing matched.
    var error: String?
    var textCandidates = 0
    var vectorCandidates = 0
    var vectorsScanned = 0
    var textMs = 0.0
    var embedMs = 0.0
    var scanMs = 0.0
}

/// Gives the query its vector. Returns nil at once when the embedding model is not loaded: a search never waits for it.
protocol QueryEmbedding: Sendable {
    var modelID: String { get }
    func embedQuery(_ text: String) async -> [Float]?
}

/// Search over the saved conversation (context plan 4.9): full text (BM25) and embeddings (cosine), the top 30 of
/// each fused by reciprocal rank. Used by recall and the memory tool.
struct TimelineSearch: Sendable {
    enum Mode: String, Sendable { case hybrid, text, vector }

    static let branchTop = 30
    static let rrfK = 60.0

    let store: TimelineStore
    var embedder: QueryEmbedding?

    /// Search over the app's saved conversation with the search model.
    @MainActor static var live: TimelineSearch { TimelineSearch(store: TimelineRecorder.shared.store, embedder: MemoryEmbedder.shared) }

    /// - Parameters:
    ///   - excluding: row numbers that are already in the prompt (the live window); never returned.
    ///   - newest: the user turn the query is, when it is one: its own vector is written now instead of in a break.
    func search(_ query: String, from: Date? = nil, to: Date? = nil, limit: Int = 5,
                excluding: [ClosedRange<Int64>] = [], mode: Mode = .hybrid, newest: TimelineTurn? = nil) async -> SearchOutcome {
        defer { if let newest { remember(newest) } }
        var out = SearchOutcome()
        let clock = ContinuousClock()
        var text: [TimelineStore.Candidate] = []
        var vector: [TimelineStore.Candidate] = []
        var queryVector: [Float]?
        do {
            if mode != .vector, let match = SearchQuery.fts(query) {
                let t0 = clock.now
                text = try await store.textCandidates(match: match, from: from, to: to, excluding: excluding, limit: Self.branchTop)
                out.textMs = (clock.now - t0).ms
            }
            if mode != .text, let embedder {
                let t0 = clock.now
                let q = await embedder.embedQuery(query)
                out.embedMs = (clock.now - t0).ms
                queryVector = q
                if let q {
                    let t1 = clock.now
                    let scan = try await store.vectorCandidates(model: embedder.modelID, query: q, from: from, to: to,
                                                                excluding: excluding, limit: Self.branchTop)
                    out.scanMs = (clock.now - t1).ms
                    vector = scan.top
                    out.vectorsScanned = scan.scanned
                    out.usedVectors = scan.scanned > 0
                }
            }
            out.textCandidates = text.count
            out.vectorCandidates = vector.count
            let fused = Self.fuse(text: text.map(\.seq), vector: vector.map(\.seq))
            let cosine = Dictionary(vector.map { ($0.seq, Float($0.score)) }, uniquingKeysWith: { a, _ in a })
            var hits = try await store.resolve(fused, limit: limit, excluding: excluding)
            for i in hits.indices {
                let seq = hits[i].turn.seq
                if let c = cosine[seq] {
                    hits[i].cosine = c
                } else if let q = queryVector, let embedder, let v = try await store.vector(kind: "turn", ref: String(seq), model: embedder.modelID), v.count == q.count {
                    hits[i].cosine = vDSP.dot(q, v)   // found by its words only: recall still needs its similarity
                }
            }
            out.hits = hits
        } catch {
            logger.error("[search] failed: \(String(describing: error))")
            out.error = String(describing: error)
        }
        return out
    }

    /// Writes the vector of the newest user turn after its search has answered, so the turn does not wait for it.
    private func remember(_ turn: TimelineTurn) {
        guard let embedder = embedder as? MemoryEmbedder, embedder.loadedFlag.value,
              EmbeddingJob.wordCount(turn.text) >= EmbeddingJob.minWords else { return }
        let store = store
        Task.detached(priority: .utility) {
            guard let v = try? await embedder.embed(turn.text, query: false) else { return }
            try? await store.putVector(of: turn, model: embedder.modelID, vector: v)
        }
    }

    struct Fused: Equatable, Sendable {
        var seq: Int64
        var score: Double
        var textRank: Int?
        var vectorRank: Int?
    }

    /// Reciprocal rank fusion with equal weights: `score = Σ 1 / (k + rank)`. Ties keep the better single rank, then
    /// the newer row.
    static func fuse(text: [Int64], vector: [Int64]) -> [Fused] {
        var bySeq: [Int64: Fused] = [:]
        for (i, seq) in text.enumerated() where bySeq[seq]?.textRank == nil {
            bySeq[seq, default: Fused(seq: seq, score: 0)].textRank = i + 1
            bySeq[seq]!.score += 1 / (rrfK + Double(i + 1))
        }
        for (i, seq) in vector.enumerated() where bySeq[seq]?.vectorRank == nil {
            bySeq[seq, default: Fused(seq: seq, score: 0)].vectorRank = i + 1
            bySeq[seq]!.score += 1 / (rrfK + Double(i + 1))
        }
        func best(_ f: Fused) -> Int { min(f.textRank ?? .max, f.vectorRank ?? .max) }
        return bySeq.values.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if best($0) != best($1) { return best($0) < best($1) }
            return $0.seq > $1.seq
        }
    }
}

private extension Duration {
    var ms: Double { Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15 }
}

// MARK: - Store side

extension TimelineStore {
    /// A row of one search branch, best first.
    struct Candidate: Equatable, Sendable {
        var seq: Int64
        /// BM25 rank (lower is better) or cosine similarity (higher is better).
        var score: Double
    }

    private func rangeFilter(_ column: String, _ ranges: [ClosedRange<Int64>]) -> String {
        ranges.map { _ in " AND NOT (\(column) BETWEEN ? AND ?)" }.joined()
    }

    /// Full-text branch: the best `limit` saved turns for an FTS5 query, ranked by BM25.
    func textCandidates(match: String, from: Date?, to: Date?, excluding: [ClosedRange<Int64>], limit: Int) throws -> [Candidate] {
        let s = try statement("""
            SELECT CAST(ref AS INTEGER), rank FROM search
            WHERE search MATCH ? AND kind = 'turn' AND CAST(ts AS REAL) BETWEEN ? AND ?\(rangeFilter("CAST(ref AS INTEGER)", excluding))
            ORDER BY rank LIMIT ?
            """)
        defer { sqlite3_reset(s) }
        bind(s, 1, match)
        sqlite3_bind_double(s, 2, from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        sqlite3_bind_double(s, 3, to?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
        var i: Int32 = 4
        for r in excluding {
            sqlite3_bind_int64(s, i, r.lowerBound); sqlite3_bind_int64(s, i + 1, r.upperBound); i += 2
        }
        sqlite3_bind_int64(s, i, Int64(limit))
        var out: [Candidate] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("full-text search") }
            out.append(Candidate(seq: sqlite3_column_int64(s, 0), score: sqlite3_column_double(s, 1)))
        }
        return out
    }

    /// Embedding branch: scans every stored vector of `model` in batches (Accelerate, no index) and returns the
    /// `limit` most similar turns. Vectors are L2-normalised when written, so the dot product is the cosine.
    func vectorCandidates(model: String, query: [Float], from: Date?, to: Date?, excluding: [ClosedRange<Int64>],
                          limit: Int) throws -> (top: [Candidate], scanned: Int) {
        let dim = query.count
        guard dim > 0, limit > 0 else { return ([], 0) }
        let s = try statement("""
            SELECT seq, vec FROM vectors
            WHERE model = ? AND kind = 'turn' AND dim = ? AND ts BETWEEN ? AND ?\(rangeFilter("seq", excluding))
            """)
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        sqlite3_bind_int64(s, 2, Int64(dim))
        sqlite3_bind_double(s, 3, from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        sqlite3_bind_double(s, 4, to?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
        var i: Int32 = 5
        for r in excluding {
            sqlite3_bind_int64(s, i, r.lowerBound); sqlite3_bind_int64(s, i + 1, r.upperBound); i += 2
        }

        let batchRows = 1024
        let bytes = dim * MemoryLayout<Float>.size
        var matrix = [Float](repeating: 0, count: batchRows * dim)
        var seqs = [Int64](repeating: 0, count: batchRows)
        var scores = [Float](repeating: 0, count: batchRows)
        var top: [Candidate] = []   // best first, at most `limit`
        var scanned = 0, filled = 0

        func flush() {
            guard filled > 0 else { return }
            vDSP_mmul(matrix, 1, query, 1, &scores, 1, vDSP_Length(filled), 1, vDSP_Length(dim))
            for r in 0..<filled {
                let score = Double(scores[r])
                if top.count == limit, score <= top[limit - 1].score { continue }
                let at = top.firstIndex { score > $0.score } ?? top.count
                top.insert(Candidate(seq: seqs[r], score: score), at: at)
                if top.count > limit { top.removeLast() }
            }
            scanned += filled
            filled = 0
        }

        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("vector scan") }
            guard Int(sqlite3_column_bytes(s, 1)) == bytes, let blob = sqlite3_column_blob(s, 1) else { continue }
            seqs[filled] = sqlite3_column_int64(s, 0)
            matrix.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: filled * bytes).copyMemory(from: blob, byteCount: bytes) }
            filled += 1
            if filled == batchRows { flush() }
        }
        flush()
        return (top, scanned)
    }

    /// Turns the fused ranking into hits: each turn with the other half of its exchange. A hit whose exchange is
    /// already shown by a better hit is dropped.
    func resolve(_ fused: [TimelineSearch.Fused], limit: Int, excluding: [ClosedRange<Int64>] = []) throws -> [MemoryHit] {
        var hits: [MemoryHit] = []
        var shown = Set<Int64>()
        for f in fused {
            if hits.count >= limit { break }
            if shown.contains(f.seq) { continue }
            guard let turn = try turn(seq: f.seq), turn.role == .user || turn.role == .assistant else { continue }
            // A neighbour that is already in the prompt is not repeated.
            let neighbour = try neighbour(of: turn).flatMap { n in excluding.contains { $0.contains(n.seq) } ? nil : n }
            shown.insert(turn.seq)
            if let neighbour { shown.insert(neighbour.seq) }
            hits.append(MemoryHit(turn: turn, neighbour: neighbour, score: f.score, textRank: f.textRank, vectorRank: f.vectorRank))
        }
        return hits
    }

    func turn(seq: Int64) throws -> TimelineTurn? {
        try turns(fromSeq: seq, limit: 1).first { $0.seq == seq }
    }

    /// The reply that follows a user turn, or the user turn a reply answers; nil when the adjacent row is neither.
    func neighbour(of t: TimelineTurn) throws -> TimelineTurn? {
        switch t.role {
        case .user:
            // Tool rows sit between a question and its reply.
            let s = try statement("SELECT seq FROM turns WHERE seq > ? AND role != 'tool' ORDER BY seq LIMIT 1")
            sqlite3_bind_int64(s, 1, t.seq)
            let next: Int64? = sqlite3_step(s) == SQLITE_ROW ? sqlite3_column_int64(s, 0) : nil
            sqlite3_reset(s)
            guard let next, let row = try turn(seq: next), row.role == .assistant else { return nil }
            return row
        case .assistant:
            let s = try statement("SELECT seq FROM turns WHERE seq < ? AND role != 'tool' ORDER BY seq DESC LIMIT 1")
            sqlite3_bind_int64(s, 1, t.seq)
            let previous: Int64? = sqlite3_step(s) == SQLITE_ROW ? sqlite3_column_int64(s, 0) : nil
            sqlite3_reset(s)
            guard let previous, let row = try turn(seq: previous), row.role == .user else { return nil }
            return row
        case .tool, .reset:
            return nil
        }
    }

    // MARK: Embedding backlog

    /// Saved turns after `afterSeq` that have no vector of `model` yet, oldest first.
    func turnsWithoutVector(model: String, afterSeq: Int64, limit: Int) throws -> [TimelineTurn] {
        let s = try statement("""
            SELECT seq, id, ts, role, text, raw, meta FROM turns t
            WHERE seq > ? AND role IN ('user', 'assistant') AND words(text) >= \(EmbeddingJob.minWords)
              AND NOT EXISTS (SELECT 1 FROM vectors v WHERE v.kind = 'turn' AND v.ref = CAST(t.seq AS TEXT) AND v.model = ?)
            ORDER BY seq LIMIT ?
            """)
        sqlite3_bind_int64(s, 1, afterSeq)
        bind(s, 2, model)
        sqlite3_bind_int64(s, 3, Int64(limit))
        return try readTurns(s)
    }

    /// How many saved turns still wait for a vector of `model` (turns of fewer than three words never get one).
    func vectorBacklog(model: String) -> Int {
        guard let s = try? statement("""
            SELECT COUNT(*) FROM turns t
            WHERE role IN ('user', 'assistant') AND words(text) >= \(EmbeddingJob.minWords)
              AND NOT EXISTS (SELECT 1 FROM vectors v WHERE v.kind = 'turn' AND v.ref = CAST(t.seq AS TEXT) AND v.model = ?)
            """) else { return 0 }
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
    }

    func vectorCount(model: String) -> Int {
        guard let s = try? statement("SELECT COUNT(*) FROM vectors WHERE model = ?") else { return 0 }
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
    }

    /// Reads one stored vector back (tests).
    func vector(kind: String, ref: String, model: String) throws -> [Float]? {
        let s = try statement("SELECT vec FROM vectors WHERE kind = ? AND ref = ? AND model = ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, kind); bind(s, 2, ref); bind(s, 3, model)
        guard sqlite3_step(s) == SQLITE_ROW, let blob = sqlite3_column_blob(s, 0) else { return nil }
        let n = Int(sqlite3_column_bytes(s, 0)) / MemoryLayout<Float>.size
        return [Float](unsafeUninitializedCapacity: n) { buf, count in
            UnsafeMutableRawBufferPointer(buf).copyMemory(from: UnsafeRawBufferPointer(start: blob, count: n * MemoryLayout<Float>.size))
            count = n
        }
    }
}
