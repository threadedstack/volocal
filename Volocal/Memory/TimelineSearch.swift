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

    /// One FTS5 match expression per search term, in order: the term quoted, the last one with a prefix match. Empty when
    /// the text has no search term.
    static func termMatches(_ text: String) -> [String] {
        let t = terms(text)
        return t.enumerated().map { i, term in i == t.count - 1 ? "\"\(term)\"*" : "\"\(term)\"" }
    }

    /// `"dana" OR "wedding" OR "jun"*`: every term quoted, joined with OR, prefix match on the last one. Nil when the
    /// text has no search term.
    static func fts(_ text: String) -> String? {
        let m = termMatches(text)
        return m.isEmpty ? nil : m.joined(separator: " OR ")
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
    /// Rank in the full-text branch (1 = best), nil = the row has no full-text match.
    var textRank: Int?
    /// Rank in the embedding branch, and the cosine similarity to the query (nil = the row has no vector).
    var vectorRank: Int?
    var cosine: Float?
    /// Set when the hit is a note, summary or fact rather than a saved turn (4.9); `turn` is then a stand-in carrying its text and date, and
    /// `neighbour` is nil. Recall (4.10) never has one: it searches the turns.
    var entry: MemoryEntryHit?
}

/// A note, summary or fact that a search found (context plan 4.9).
struct MemoryEntryHit: Equatable, Sendable {
    var id: UUID
    /// `note`, `summary` or `fact`.
    var kind: String
    var text: String
    var ts: Date
    /// The rows it covers (a fact: its source row twice).
    var firstSeq: Int64
    var lastSeq: Int64
}

struct SearchOutcome: Sendable {
    var hits: [MemoryHit] = []
    /// False = the full-text branch answered alone (the embedding call failed, or no vectors).
    var usedVectors = false
    /// Set when the search itself failed (the store could not be read): `hits` is then empty because of the failure, not because nothing matched.
    var error: String?
    var textCandidates = 0
    var vectorCandidates = 0
    var vectorsScanned = 0
    /// Rows both branches ranked and rows that passed the caller's gate (and so were read back as hits).
    var ranked = 0
    var textMs = 0.0
    var embedMs = 0.0
    var scanMs = 0.0
}

/// Gives the query its vector, or throws when the embedding call fails.
protocol QueryEmbedding: Sendable {
    var modelID: String { get }
    func embedQuery(_ text: String) async throws -> [Float]
    /// The vector of a passage as stored text (no query prefix), answered with a query's priority: idle work being stopped does not refuse it.
    func embedPassage(_ text: String) async throws -> [Float]
    /// The number of word pieces the embedding model's own tokenizer splits each word into (no special tokens).
    func wordPieces(_ words: [String]) async -> [Int]
}

/// Search over the saved conversation (context plan 4.9): full text (BM25) and embeddings (cosine), every matching
/// row of each fused by reciprocal rank. Used by recall and the memory tool.
struct TimelineSearch: Sendable {
    enum Mode: String, Sendable { case hybrid, text, vector }

    /// The constant of reciprocal rank fusion (Cormack et al. 2009): a ranking parameter, not a bound.
    static let rrfK = 60.0

    let store: TimelineStore
    var embedder: QueryEmbedding?

    /// Search over the app's saved conversation with the search model.
    @MainActor static var live: TimelineSearch { TimelineSearch(store: TimelineRecorder.shared.store, embedder: MemoryEmbedder.shared) }

    /// - Parameters:
    ///   - excluding: row numbers the prompt already shows (the live window, and the spans of what a memory block shows);
    ///     never returned, and no row inside them is a hit's neighbour.
    ///   - limit: how many hits to return; nil returns every hit that passes `gate`.
    ///   - newest: the user turn the query is, when it is one: its own vector is written now instead of in a break.
    func search(_ query: String, from: Date? = nil, to: Date? = nil, limit: Int? = nil,
                excluding: [ClosedRange<Int64>] = [], mode: Mode = .hybrid, newest: TimelineTurn? = nil) async -> SearchOutcome {
        defer { if let newest { remember(newest) } }
        var out = SearchOutcome()
        let clock = ContinuousClock()
        var text: [TimelineStore.Candidate] = []
        var vector: [TimelineStore.Candidate] = []
        do {
            if mode != .vector {
                let matches = SearchQuery.termMatches(query)
                if !matches.isEmpty {
                    let t0 = clock.now
                    text = try await store.textCandidates(matches: matches, from: from, to: to, excluding: excluding)
                    out.textMs = (clock.now - t0).ms
                }
            }
            if mode != .text, let embedder {
                let t0 = clock.now
                let q = try? await embedder.embedQuery(query)
                out.embedMs = (clock.now - t0).ms
                if let q {
                    let t1 = clock.now
                    let scan = try await store.vectorCandidates(model: embedder.modelID, query: q, from: from, to: to, excluding: excluding, hub: nil)
                    out.scanMs = (clock.now - t1).ms
                    vector = scan.ranked
                    out.vectorsScanned = scan.scanned
                    out.usedVectors = scan.scanned > 0
                }
            }
            out.textCandidates = text.count
            out.vectorCandidates = vector.count
            let fused = Self.fuse(text: text, vector: vector)
            out.ranked = fused.count
            out.hits = try await store.resolve(fused, limit: limit, excluding: excluding)
            // The notes, summaries and facts (4.9): ranked the same way, outside what the prompt shows, and merged with the turns by score.
            let entries = try await searchEntries(query, from: from, to: to, excluding: excluding, mode: mode)
            if !entries.isEmpty {
                out.hits = (out.hits + entries).sorted { $0.score != $1.score ? $0.score > $1.score : $0.turn.seq > $1.turn.seq }
                if let limit { out.hits = Array(out.hits.prefix(limit)) }
            }
        } catch {
            logger.error("[search] failed: \(String(describing: error))")
            out.error = String(describing: error)
        }
        return out
    }

    /// Full text and embeddings over the notes, summaries and facts, fused like the turns' (reciprocal rank). A hit is dropped when the prompt
    /// shows it: when the rows it covers lie inside a range of `excluding` (the live window, the spans of the entries and facts the memory block
    /// shows), because the content is already in the prompt as the entry shown. What the memory block cut is not excluded.
    func searchEntries(_ query: String, from: Date?, to: Date?, excluding: [ClosedRange<Int64>], mode: Mode) async throws -> [MemoryHit] {
        var text: [TimelineStore.EntryRef] = []
        var vector: [TimelineStore.EntryRef] = []
        if mode != .vector {
            let matches = SearchQuery.termMatches(query)
            if !matches.isEmpty { text = try await store.entryTextCandidates(matches: matches, from: from, to: to) }
        }
        if mode != .text, let embedder, let q = try? await embedder.embedQuery(query) {
            vector = try await store.entryVectorCandidates(model: embedder.modelID, query: q, from: from, to: to)
        }
        // Each entry gets a number for the fusion; the fusion is the turns'.
        var index: [String: Int64] = [:]
        var refs: [TimelineStore.EntryRef] = []
        func number(_ r: TimelineStore.EntryRef) -> Int64 {
            if let i = index[r.ref] { return i }
            let i = Int64(refs.count); index[r.ref] = i; refs.append(r); return i
        }
        let fused = Self.fuse(text: text.map { TimelineStore.Candidate(seq: number($0), score: 0) },
                              vector: vector.map { TimelineStore.Candidate(seq: number($0), score: $0.score) })
        var hits: [MemoryHit] = []
        for f in fused {
            let r = refs[Int(f.seq)]
            guard let e = try await store.entryHit(kind: r.kind, ref: r.ref) else { continue }
            if excluding.contains(where: { $0.lowerBound <= e.firstSeq && e.lastSeq <= $0.upperBound }) { continue }
            let stand = TimelineTurn(seq: e.firstSeq, id: e.id, ts: e.ts, role: .assistant, text: e.text)
            hits.append(MemoryHit(turn: stand, neighbour: nil, score: f.score, textRank: f.textRank, vectorRank: f.vectorRank, cosine: f.cosine, entry: e))
        }
        return hits
    }

    /// What one recall search found and why (context plan 4.10).
    struct RecallOutcome: Sendable {
        /// Why recall was skipped (`embedding failed`, `calibration is for another embedding model`); nil = searched.
        var skipped: String?
        var hits: [MemoryHit] = []
        var decision = RecallGate.Decision(rows: 0)
        /// The rows only the term-kind rule passed, and the rows above the drop that passed by the gap.
        var termRows: Set<Int64> = []
        var gapRows: Set<Int64> = []
        var rowsSearched = 0
        var embedMs = 0.0, scanMs = 0.0
        /// The topic rules whose phrase the utterance passes (context plan 4.13), in the order they were asked for, and the gate's decision over
        /// the phrases (the gap rule needs two or more) with the ones only the term-kind rule passed.
        var topicRefs: [String] = []
        var topicDecision = RecallGate.Decision(rows: 0)
        var topicTermRefs: Set<String> = []
        /// The best rows by corrected score with their cosine, hub mean and corrected score, for the probe.
        var top: [(seq: Int64, cosine: Double, hub: Double, corrected: Double)] = []
    }

    /// Recall: the gap rule and the term-kind rule over the stored turns outside `excluding`, best first by fused rank. Needs the embedding model
    /// (its vectors and its vocabulary); when the embedding call throws nothing is searched and the turn does not wait.
    /// `topics`: the topic rules to gate with the same query (the rule ids that are on, in list order): the same union gate over their phrases,
    /// the one query embedding shared. `memory: false` runs only that (the Memory tab's switch is for recalled memory, not for rules).
    func recall(_ query: String, calibration: RecallCalibration?, from: Date? = nil, to: Date? = nil, excluding: [ClosedRange<Int64>] = [], newest: TimelineTurn? = nil, survey: Int = 0,
                memory: Bool = true, topics: [String] = []) async -> RecallOutcome {
        defer { if let newest { remember(newest) } }
        var out = RecallOutcome()
        guard let embedder, let calibration else { out.skipped = "no calibration"; return out }
        guard calibration.embedder.id == embedder.modelID else { out.skipped = "calibration is for another embedding model"; return out }
        let clock = ContinuousClock()
        let t0 = clock.now
        guard let q = try? await embedder.embedQuery(query) else { out.skipped = "embedding failed"; return out }
        out.embedMs = (clock.now - t0).ms
        if Task.isCancelled { out.skipped = "cancelled"; return out }
        Self.scansStarted += 1
        do {
            let hub = try await store.hubSum(model: embedder.modelID, dim: q.count)
            let t1 = clock.now
            // Unsorted: the gap rule sorts the rows above the mean itself, and the cosine order is needed only for the few rows that pass.
            let scan = try await store.vectorCandidates(model: embedder.modelID, query: q, from: from, to: to, excluding: excluding, hub: hub, sortedByScore: false)
            out.scanMs = (clock.now - t1).ms
            try Task.checkCancellation()
            if !topics.isEmpty {
                // The gate over the search table's rows with the topic phrases among them (context plan 4.13, 4.10): the stored turns outside the
                // live window and the phrases of the rules that are on (negative row numbers), each phrase with its hub mean against the stored
                // turns. A phrase that passes injects its rule; the turns that pass belong to recall, not to this.
                let rows = try await store.topicCandidates(model: embedder.modelID, query: q, refs: topics, hub: hub)
                let phrases = rows.enumerated().map { TimelineStore.Candidate(seq: -Int64($0.offset + 1), score: $0.element.score, hub: $0.element.hub) }
                let decision = RecallGate.decide(scan.ranked + phrases)
                out.topicDecision = decision
                var passing = Set(decision.rowsAbove(cut: calibration.phraseCut).filter { $0 < 0 }.map { rows[Int(-$0 - 1)].ref })
                let matches = SearchQuery.termMatches(query), words = SearchQuery.terms(query)
                var kindMatches: [String] = []
                for (i, n) in (await embedder.wordPieces(words)).enumerated() where n > 1 && i < matches.count { kindMatches.append(matches[i]) }
                out.topicTermRefs = try await store.topicTermRefs(matches: kindMatches, refs: topics)
                passing.formUnion(out.topicTermRefs)
                out.topicRefs = topics.filter { passing.contains($0) }
                try Task.checkCancellation()
            }
            guard memory else { return out }
            out.rowsSearched = scan.scanned
            out.decision = RecallGate.decide(scan.ranked)
            out.gapRows = Set(out.decision.rowsAbove(cut: calibration.cut))
            if survey > 0 {
                let hq = scan.ranked.isEmpty ? 0 : scan.ranked.reduce(0) { $0 + $1.score } / Double(scan.ranked.count)
                out.top = scan.ranked.map { (seq: $0.seq, cosine: $0.score, hub: $0.hub, corrected: 2 * $0.score - hq - $0.hub) }.sorted { $0.corrected > $1.corrected }.prefix(survey).map { $0 }
            }
            // The term-kind rule: query terms that split into several word pieces, and the rows their (prefix on the last term) match finds.
            let matches = SearchQuery.termMatches(query)
            let words = SearchQuery.terms(query)
            try Task.checkCancellation()
            var kindMatches: [String] = []
            for (i, n) in (await embedder.wordPieces(words)).enumerated() where n > 1 && i < matches.count { kindMatches.append(matches[i]) }
            out.termRows = try await store.termRows(matches: kindMatches, from: from, to: to, excluding: excluding)
            try Task.checkCancellation()
            let passing = out.gapRows.union(out.termRows)
            guard !passing.isEmpty else { return out }
            let text = try await store.textCandidates(matches: matches, from: from, to: to, excluding: excluding)
            let byCosine = scan.ranked.sorted { $0.score != $1.score ? $0.score > $1.score : $0.seq > $1.seq }
            let fused = Self.fuse(text: text, vector: byCosine).filter { passing.contains($0.seq) }
            out.hits = try await store.resolve(fused, limit: nil, excluding: excluding)
        } catch is CancellationError {
            out.skipped = "cancelled"
            out.hits = []
        } catch {
            logger.error("[recall] failed: \(String(describing: error))")
        }
        return out
    }

    /// Scans started by `recall` (a test hook: late work of a recall whose wait passed must not reach the scan).
    nonisolated(unsafe) static var scansStarted = 0

    /// Writes the vector of the newest user turn after its search has answered, so the turn does not wait for it.
    private func remember(_ turn: TimelineTurn) {
        guard let embedder = embedder as? MemoryEmbedder,
              !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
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
        /// The embedding branch's raw score for the row: its cosine to the query.
        var cosine: Float?
    }

    /// Reciprocal rank fusion with equal weights: `score = Σ 1 / (k + rank)`. Each branch lists its rows best first and
    /// carries its raw score through. Ties keep the better single rank, then the newer row.
    static func fuse(text: [TimelineStore.Candidate], vector: [TimelineStore.Candidate]) -> [Fused] {
        var bySeq: [Int64: Fused] = [:]
        for (i, c) in text.enumerated() where bySeq[c.seq]?.textRank == nil {
            bySeq[c.seq, default: Fused(seq: c.seq, score: 0)].textRank = i + 1
            bySeq[c.seq]!.score += 1 / (rrfK + Double(i + 1))
        }
        for (i, c) in vector.enumerated() where bySeq[c.seq]?.vectorRank == nil {
            bySeq[c.seq, default: Fused(seq: c.seq, score: 0)].vectorRank = i + 1
            bySeq[c.seq]!.cosine = Float(c.score)
            bySeq[c.seq]!.score += 1 / (rrfK + Double(i + 1))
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
        /// The embedding branch's cosine similarity (higher is better); 0 for a full-text row, which has only its rank.
        var score: Double
        /// The row's hub mean: the mean cosine of the row to every other stored row (`TimelineHub.swift`); 0 when not asked for.
        var hub: Double = 0
    }

    private func rangeFilter(_ column: String, _ ranges: [ClosedRange<Int64>]) -> String {
        ranges.map { _ in " AND NOT (\(column) BETWEEN ? AND ?)" }.joined()
    }

    /// Full-text branch: every saved turn that matches any of the query's terms, best BM25 first (its rank is all the branch gives).
    /// `kind` is the kind of row searched (`turn` for memory, `passage` for the knowledge file) and `limit` keeps the best rows only; the defaults are
    /// memory search's own statement.
    func textCandidates(matches: [String], from: Date?, to: Date?, excluding: [ClosedRange<Int64>],
                        kind: String = "turn", limit: Int? = nil) throws -> [Candidate] {
        guard !matches.isEmpty else { return [] }
        let s = try statement("SELECT CAST(ref AS INTEGER) FROM search WHERE search MATCH ? AND \(turnFilter(excluding, kind: kind)) ORDER BY rank\(limit == nil ? "" : " LIMIT ?")")
        defer { sqlite3_reset(s) }
        bind(s, 1, matches.joined(separator: " OR "))
        bindTurnFilter(s, from: 2, from, to, excluding)
        if let limit { sqlite3_bind_int64(s, Int32(4 + 2 * excluding.count), Int64(limit)) }
        var out: [Candidate] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("full-text search") }
            out.append(Candidate(seq: sqlite3_column_int64(s, 0), score: 0))
        }
        return out
    }

    /// The saved turns any of `matches` (one FTS5 expression per term) finds: the rows the term-kind rule looks at.
    func termRows(matches: [String], from: Date? = nil, to: Date? = nil, excluding: [ClosedRange<Int64>]) throws -> Set<Int64> {
        var out = Set<Int64>()
        for m in matches {
            let s = try statement("SELECT CAST(ref AS INTEGER) FROM search WHERE search MATCH ? AND \(turnFilter(excluding))")
            defer { sqlite3_reset(s) }
            bind(s, 1, m)
            bindTurnFilter(s, from: 2, from, to, excluding)
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastError("full-text search") }
                out.insert(sqlite3_column_int64(s, 0))
            }
        }
        return out
    }

    /// `kind` is one of the store's own constants (never user text), so it is written into the statement.
    private func turnFilter(_ excluding: [ClosedRange<Int64>], kind: String = "turn") -> String {
        "kind = '\(kind)' AND CAST(ts AS REAL) BETWEEN ? AND ?\(rangeFilter("CAST(ref AS INTEGER)", excluding))"
    }

    private func bindTurnFilter(_ s: OpaquePointer, from i0: Int32, _ from: Date?, _ to: Date?, _ excluding: [ClosedRange<Int64>]) {
        sqlite3_bind_double(s, i0, from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        sqlite3_bind_double(s, i0 + 1, to?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
        var i = i0 + 2
        for r in excluding { sqlite3_bind_int64(s, i, r.lowerBound); sqlite3_bind_int64(s, i + 1, r.upperBound); i += 2 }
    }

    /// Embedding branch: scans every stored vector of `model` in batches (Accelerate, no index) and returns every turn
    /// scored, most similar first. Vectors are L2-normalised when written, so the dot product is the cosine.
    /// `kind` is the kind of row scanned (`turn` for memory, `passage` or `article` for the knowledge file); `only` limits the scan to rows whose `seq`
    /// lies in one of the ranges (nil = every row). The defaults are memory search's own statement.
    func vectorCandidates(model: String, query: [Float], from: Date?, to: Date?, excluding: [ClosedRange<Int64>],
                          hub: HubSum? = nil, sortedByScore: Bool = true, kind: String = "turn",
                          only: [ClosedRange<Int64>]? = nil) throws -> (ranked: [Candidate], scanned: Int) {
        let dim = query.count
        guard dim > 0 else { return ([], 0) }
        if let only, only.isEmpty { return ([], 0) }
        let onlyFilter = only.map { r in " AND (" + r.map { _ in "seq BETWEEN ? AND ?" }.joined(separator: " OR ") + ")" } ?? ""
        let s = try statement("""
            SELECT seq, vec FROM vectors
            WHERE model = ? AND kind = '\(kind)' AND dim = ? AND ts BETWEEN ? AND ?\(rangeFilter("seq", excluding))\(onlyFilter)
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
        for r in only ?? [] {
            sqlite3_bind_int64(s, i, r.lowerBound); sqlite3_bind_int64(s, i + 1, r.upperBound); i += 2
        }

        let batchRows = 1024
        let bytes = dim * MemoryLayout<Float>.size
        var matrix = [Float](repeating: 0, count: batchRows * dim)
        var seqs = [Int64](repeating: 0, count: batchRows)
        var scores = [Float](repeating: 0, count: batchRows)
        var all: [Candidate] = []
        var scanned = 0, filled = 0
        // Each row's hub mean is `(v · Σ - 1) / (N - 1)` over all N stored rows of the model, with Σ their running sum.
        let sumF = hub.map { $0.sum.map { Float($0) } }
        var hubDots = [Float](repeating: 0, count: batchRows)
        let others = Double(max(1, (hub?.count ?? 1) - 1))

        func flush() throws {
            try Task.checkCancellation()   // a scan of 40,000 rows stops at the next batch of rows once its turn has moved on
            guard filled > 0 else { return }
            vDSP_mmul(matrix, 1, query, 1, &scores, 1, vDSP_Length(filled), 1, vDSP_Length(dim))
            if let sumF { vDSP_mmul(matrix, 1, sumF, 1, &hubDots, 1, vDSP_Length(filled), 1, vDSP_Length(dim)) }
            for r in 0..<filled { all.append(Candidate(seq: seqs[r], score: Double(scores[r]), hub: sumF == nil ? 0 : (Double(hubDots[r]) - 1) / others)) }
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
            if filled == batchRows { try flush() }
        }
        try flush()
        if sortedByScore { all.sort { $0.score != $1.score ? $0.score > $1.score : $0.seq > $1.seq } }
        return (all, scanned)
    }

    /// Turns the fused ranking into hits: each turn with the other half of its exchange. A hit whose exchange is
    /// already shown by a better hit is dropped.
    func resolve(_ fused: [TimelineSearch.Fused], limit: Int? = nil, excluding: [ClosedRange<Int64>] = []) throws -> [MemoryHit] {
        var hits: [MemoryHit] = []
        var shown = Set<Int64>()
        for f in fused {
            if let limit, hits.count >= limit { break }
            if shown.contains(f.seq) { continue }
            guard let turn = try turn(seq: f.seq), turn.role == .user || turn.role == .assistant else { continue }
            // A neighbour that is already in the prompt is not repeated.
            let neighbour = try neighbour(of: turn).flatMap { n in excluding.contains { $0.contains(n.seq) } ? nil : n }
            shown.insert(turn.seq)
            if let neighbour { shown.insert(neighbour.seq) }
            hits.append(MemoryHit(turn: turn, neighbour: neighbour, score: f.score, textRank: f.textRank,
                                  vectorRank: f.vectorRank, cosine: f.cosine))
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
            WHERE seq > ? AND role IN ('user', 'assistant') AND words(text) > 0
              AND NOT EXISTS (SELECT 1 FROM vectors v WHERE v.kind = 'turn' AND v.ref = CAST(t.seq AS TEXT) AND v.model = ?)
            ORDER BY seq LIMIT ?
            """)
        sqlite3_bind_int64(s, 1, afterSeq)
        bind(s, 2, model)
        sqlite3_bind_int64(s, 3, Int64(limit))
        return try readTurns(s)
    }

    /// How many saved turns still wait for a vector of `model` (a turn with no text never gets one).
    func vectorBacklog(model: String) -> Int {
        guard let s = try? statement("""
            SELECT COUNT(*) FROM turns t
            WHERE role IN ('user', 'assistant') AND words(text) > 0
              AND NOT EXISTS (SELECT 1 FROM vectors v WHERE v.kind = 'turn' AND v.ref = CAST(t.seq AS TEXT) AND v.model = ?)
            """) else { return 0 }
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : 0
    }

    func vectorCount(model: String) -> Int {
        guard let s = try? statement("SELECT COUNT(*) FROM vectors WHERE kind = 'turn' AND model = ?") else { return 0 }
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

// MARK: - Notes, summaries and facts (4.9)

extension TimelineStore {
    struct EntryRef: Equatable, Sendable {
        var kind: String
        var ref: String
        var score: Double = 0
    }

    private static let entryKinds = "('note', 'summary', 'fact')"

    /// Full-text branch over the notes, summaries and facts, best BM25 first.
    func entryTextCandidates(matches: [String], from: Date?, to: Date?) throws -> [EntryRef] {
        guard !matches.isEmpty else { return [] }
        let s = try statement("SELECT kind, ref FROM search WHERE search MATCH ? AND kind IN \(Self.entryKinds) AND CAST(ts AS REAL) BETWEEN ? AND ? ORDER BY rank")
        defer { sqlite3_reset(s) }
        bind(s, 1, matches.joined(separator: " OR "))
        sqlite3_bind_double(s, 2, from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        sqlite3_bind_double(s, 3, to?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
        var out: [EntryRef] = []
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("entry full-text search") }
            out.append(EntryRef(kind: text(s, 0) ?? "", ref: text(s, 1) ?? ""))
        }
        return out
    }

    /// Embedding branch over the notes, summaries and facts of `model`, most similar first (vectors are unit length: the dot product is the cosine).
    func entryVectorCandidates(model: String, query: [Float], from: Date?, to: Date?) throws -> [EntryRef] {
        let dim = query.count
        guard dim > 0 else { return [] }
        let s = try statement("SELECT kind, ref, vec FROM vectors WHERE model = ? AND kind IN \(Self.entryKinds) AND dim = ? AND ts BETWEEN ? AND ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        sqlite3_bind_int64(s, 2, Int64(dim))
        sqlite3_bind_double(s, 3, from?.timeIntervalSince1970 ?? -.greatestFiniteMagnitude)
        sqlite3_bind_double(s, 4, to?.timeIntervalSince1970 ?? .greatestFiniteMagnitude)
        var all: [EntryRef] = []
        let bytes = dim * MemoryLayout<Float>.size
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("entry vector scan") }
            guard Int(sqlite3_column_bytes(s, 2)) == bytes, let blob = sqlite3_column_blob(s, 2) else { continue }
            let p = blob.assumingMemoryBound(to: Float.self)
            var dot: Float = 0
            vDSP_dotpr(p, 1, query, 1, &dot, vDSP_Length(dim))
            all.append(EntryRef(kind: text(s, 0) ?? "", ref: text(s, 1) ?? "", score: Double(dot)))
        }
        return all.sorted { $0.score > $1.score }
    }

    /// The note, summary or fact a search ref names.
    func entryHit(kind: String, ref: String) throws -> MemoryEntryHit? {
        guard let id = UUID(uuidString: ref) else { return nil }
        if kind == "fact" {
            let s = try statement("SELECT text, source_seq, ts FROM facts WHERE id = ?")
            defer { sqlite3_reset(s) }
            bind(s, 1, ref)
            guard sqlite3_step(s) == SQLITE_ROW else { return nil }
            let seq = sqlite3_column_int64(s, 1)
            return MemoryEntryHit(id: id, kind: kind, text: text(s, 0) ?? "", ts: Date(timeIntervalSince1970: sqlite3_column_double(s, 2)), firstSeq: seq, lastSeq: seq)
        }
        guard let e = try entry(id: id) else { return nil }
        return MemoryEntryHit(id: id, kind: e.level == .note ? "note" : "summary", text: e.text, ts: e.endTs, firstSeq: e.firstSeq, lastSeq: e.lastSeq)
    }
}
