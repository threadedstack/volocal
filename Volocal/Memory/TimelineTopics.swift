import Accelerate
import Foundation
import SQLite3

/// Topic phrases in the search table (context plan 4.13): one row of kind `rule` in the full-text table and, per embedding model, one
/// vector of kind `rule`. Every recall and search query filters on `kind = 'turn'`, so a phrase is never returned by recall or the memory
/// tool; only a topic rule's gate reads these rows, with the utterance as the query. They are settings, not memory: the rule store keeps
/// the phrases, and `TopicIndex` writes them again after Erase memory, an embedder change and a launch that finds a row missing.
extension TimelineStore {
    /// The indexed phrases, by rule id.
    func topicTexts() throws -> [String: String] {
        let s = try statement("SELECT ref, text FROM search WHERE kind = 'rule'")
        defer { sqlite3_reset(s) }
        var out: [String: String] = [:]
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("topic rows") }
            if let ref = text(s, 0), let t = text(s, 1) { out[ref] = t }
        }
        return out
    }

    /// The rules whose phrase has a vector of `model`.
    func topicVectorRefs(model: String) throws -> Set<String> {
        let s = try statement("SELECT ref FROM vectors WHERE kind = 'rule' AND model = ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        var out = Set<String>()
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("topic vectors") }
            if let ref = text(s, 0) { out.insert(ref) }
        }
        return out
    }

    /// Makes the phrase rows match `phrases`: a row for a deleted rule is removed with its vectors, a changed phrase is written again
    /// (its old vectors go with it), a missing one is added. Returns whether anything changed.
    @discardableResult
    func syncTopicTexts(_ phrases: [TopicPhrase]) throws -> Bool {
        let have = try topicTexts()
        let want = Dictionary(phrases.map { ($0.id, $0.phrase) }, uniquingKeysWith: { _, last in last })
        var changed = false
        try atomic {
            for (ref, old) in have where want[ref] != old {
                try removeTopic(ref)
                changed = true
            }
            for (ref, phrase) in want where have[ref] != phrase {
                let f = try statement("INSERT INTO search(text, kind, ref, ts) VALUES(?, 'rule', ?, 0)")
                bind(f, 1, phrase); bind(f, 2, ref)
                try step(f)
                changed = true
            }
        }
        return changed
    }

    private func removeTopic(_ ref: String) throws {
        let f = try statement("DELETE FROM search WHERE kind = 'rule' AND ref = ?")
        bind(f, 1, ref)
        try step(f)
        let v = try statement("DELETE FROM vectors WHERE kind = 'rule' AND ref = ?")
        bind(v, 1, ref)
        try step(v)
    }

    /// Writes the vector of a topic phrase for `model` (not into the hub sum: the hub is the turns').
    func putTopicVector(ref: String, model: String, vector: [Float]) throws {
        let s = try statement("INSERT OR REPLACE INTO vectors(kind, ref, model, dim, vec, ts, seq) SELECT 'rule', ?, ?, ?, ?, 0, 0 WHERE EXISTS (SELECT 1 FROM search WHERE kind = 'rule' AND ref = ?)")
        bind(s, 1, ref); bind(s, 2, model)
        sqlite3_bind_int64(s, 3, Int64(vector.count))
        vector.withUnsafeBytes { _ = sqlite3_bind_blob(s, 4, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        bind(s, 5, ref)
        try step(s)
    }

    /// The stored topic phrases of `refs` scored against the query vector, each with its hub mean: the mean cosine of the phrase to every
    /// stored turn vector (`v · Σ / N`; the phrase is not itself in the sum). A phrase with no vector of `model` is not a candidate.
    func topicCandidates(model: String, query: [Float], refs: [String], hub: HubSum?) throws -> [(ref: String, score: Double, hub: Double)] {
        let dim = query.count
        guard dim > 0, !refs.isEmpty else { return [] }
        let s = try statement("SELECT ref, vec FROM vectors WHERE kind = 'rule' AND model = ? AND dim = ?")
        defer { sqlite3_reset(s) }
        bind(s, 1, model)
        sqlite3_bind_int64(s, 2, Int64(dim))
        let wanted = Set(refs), bytes = dim * MemoryLayout<Float>.size
        let sum = hub.map { $0.sum.map { Float($0) } }, n = Double(max(1, hub?.count ?? 1))
        var byRef: [String: (Double, Double)] = [:]
        while true {
            let rc = sqlite3_step(s)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError("topic scan") }
            guard let ref = text(s, 0), wanted.contains(ref), Int(sqlite3_column_bytes(s, 1)) == bytes, let blob = sqlite3_column_blob(s, 1) else { continue }
            let v = Array(UnsafeBufferPointer(start: blob.assumingMemoryBound(to: Float.self), count: dim))
            var cos: Float = 0, h: Float = 0
            vDSP_dotpr(v, 1, query, 1, &cos, vDSP_Length(dim))
            if let sum, (hub?.count ?? 0) > 0 { vDSP_dotpr(v, 1, sum, 1, &h, vDSP_Length(dim)) }
            byRef[ref] = (Double(cos), Double(h) / n)
        }
        return refs.compactMap { r in byRef[r].map { (r, $0.0, $0.1) } }
    }

    /// The topic rules (of `refs`) whose phrase any of `matches` (one FTS5 expression per term) finds: the rows the term-kind rule looks at.
    func topicTermRefs(matches: [String], refs: [String]) throws -> Set<String> {
        let wanted = Set(refs)
        var out = Set<String>()
        for m in matches {
            let s = try statement("SELECT ref FROM search WHERE search MATCH ? AND kind = 'rule'")
            defer { sqlite3_reset(s) }
            bind(s, 1, m)
            while true {
                let rc = sqlite3_step(s)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastError("topic full-text search") }
                if let ref = text(s, 0), wanted.contains(ref) { out.insert(ref) }
            }
        }
        return out
    }
}

/// Keeps the topic phrases indexed (context plan 4.13): a row of its own kind in the search table, with a vector of the loaded search model.
enum TopicIndex {
    /// Writes the phrase rows, then a vector for each phrase that has none of `model`, as far as `embed` gives one (nil = the search model
    /// is not loaded; the vector is written in a later break). Returns whether a phrase row changed and how many vectors were written.
    @discardableResult
    static func sync(store: TimelineStore, phrases: [TopicPhrase], model: String, embed: (String) async -> [Float]?) async throws -> (changed: Bool, vectors: Int) {
        let changed = try await store.syncTopicTexts(phrases)
        let have = try await store.topicVectorRefs(model: model)
        var written = 0
        for p in phrases where !have.contains(p.id) {
            guard let v = await embed(p.phrase) else { break }
            try await store.putTopicVector(ref: p.id, model: model, vector: v)
            written += 1
        }
        return (changed, written)
    }

    /// Whether the index lacks a phrase row, or a vector of `model` for one.
    static func needsWork(store: TimelineStore, phrases: [TopicPhrase], model: String) async -> (text: Bool, vectors: Bool) {
        guard let have = try? await store.topicTexts() else { return (false, false) }
        let want = Dictionary(phrases.map { ($0.id, $0.phrase) }, uniquingKeysWith: { _, last in last })
        let textStale = want != have
        let vecs = (try? await store.topicVectorRefs(model: model)) ?? []
        return (textStale, phrases.contains { !vecs.contains($0.id) })
    }
}

extension TopicIndex {
    /// Indexes the phrases when a rule is saved (context plan 4.13): the text rows, then a vector for each phrase that has none. `ready` makes
    /// the search model available (loads it when it is not loaded yet; false when it cannot be now). A phrase whose vector could not be written
    /// keeps its text row and gets the vector in a break (`TopicIndexJob`), as at launch and after Erase memory.
    static func indexOnSave(store: TimelineStore, phrases: [TopicPhrase], model: String, ready: () async -> Bool, embed: (String) async -> [Float]?) async {
        guard (try? await store.syncTopicTexts(phrases)) != nil,
              let have = try? await store.topicVectorRefs(model: model), phrases.contains(where: { !have.contains($0.id) }),
              await ready() else { return }
        _ = try? await sync(store: store, phrases: phrases, model: model, embed: embed)
    }
}

/// Indexes the topic phrases in the breaks (context plan 4.13): written when a rule is saved (the rule store pokes the idle work), at launch
/// for any rule whose row is missing, after Erase memory, and when the embedding model changes (its vectors are those of another model).
@MainActor
final class TopicIndexJob: IdleJob {
    let name = "topics"
    let order = 39

    private let store: TimelineStore
    private let model: EmbedderModel
    private let embedder: MemoryEmbedder
    private let phrases: () -> [TopicPhrase]
    private(set) var written = 0

    init(store: TimelineStore, model: EmbedderModel, embedder: MemoryEmbedder = .shared, phrases: @escaping () -> [TopicPhrase]) {
        self.store = store; self.model = model; self.embedder = embedder; self.phrases = phrases
    }

    func hasWork() async -> Bool {
        let p = phrases()
        let need = await TopicIndex.needsWork(store: store, phrases: p, model: embedder.modelID)
        if need.text { return true }
        guard need.vectors else { return false }
        // A vector needs the search model: loading it is the embedding job's own rule (after launch or the background, or when a search missed it).
        guard model.state == .ready, model.fitsNow else { return false }
        return model.isLoaded || !model.freedByMemoryWarning || embedder.wanted.value
    }

    func run(stop: IdleStop) async -> Bool {
        let p = phrases()
        var needsVectors = false
        if let need = Optional(await TopicIndex.needsWork(store: store, phrases: p, model: embedder.modelID)), need.vectors, model.state == .ready, model.fitsNow {
            needsVectors = await model.loadIfPossible()
        }
        let embedder = embedder
        do {
            let r = try await TopicIndex.sync(store: store, phrases: p, model: embedder.modelID) { text in
                guard needsVectors, !stop.requested else { return nil }
                return try? await embedder.embed(text, query: false)
            }
            written += r.vectors
            return r.changed || r.vectors > 0
        } catch {
            return false
        }
    }

    func discardProgress() {}

    var json: [String: Any] { ["written": written] }
}
