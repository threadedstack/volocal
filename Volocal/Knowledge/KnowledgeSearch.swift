import Foundation

private let logger = VLog.logger("knowledge")

enum KnowledgeSearchError: Error, Equatable, CustomStringConvertible {
    /// No pack is installed and ready.
    case noPacks

    var description: String {
        switch self {
        case .noPacks: return "no knowledge pack is installed"
        }
    }
}

/// One passage the offline search returns (section 2 of the knowledge plan): the passage as stored and the title of its article.
struct KnowledgeHit: Equatable, Sendable {
    var passage: Int64
    var title: String
    var text: String
    /// The passage's closeness to the query.
    var cosine: Float
}

/// A row of the one ranked list (section 5, step 4): every passage of the candidate articles, in fused order, with what the cut looks at.
struct KnowledgeRow: Equatable, Sendable {
    var passage: Int64
    /// Fused score and the place in each branch.
    var score: Double
    var textRank: Int?
    var vectorRank: Int?
    var cosine: Float?
}

/// What one search looked at, for the calibration and the logs.
struct KnowledgeRanking: Sendable {
    var rows: [KnowledgeRow] = []
    var candidateArticles: [Int64] = []
    var keywordRows = 0
    var articlesScanned = 0
    var passagesScanned = 0
}

/// The minimum score of the offline search, read from the bundled calibration (section 6): the lowest closeness at which no question about a subject
/// no installed pack holds gets a result. It belongs to one search model and one pack format.
struct KnowledgeCalibration: Decodable, Equatable, Sendable {
    struct Model: Decodable, Equatable, Sendable { let name: String; let version: String }
    let cut: Double
    let model: Model
    let packFormat: Int

    /// True when the cut was fitted for the app's own search model and pack format.
    var isForThisApp: Bool {
        model.name == EmbedderModel.modelID && model.version == EmbedderModel.sha256 && packFormat == KnowledgePackMeta.formatVersion
    }

    static func load(from data: Data) -> KnowledgeCalibration? { try? JSONDecoder().decode(KnowledgeCalibration.self, from: data) }

    static func load(bundle: Bundle = .main) -> KnowledgeCalibration? {
        guard let url = bundle.url(forResource: "calibration", withExtension: "json", subdirectory: "K02"),
              let data = try? Data(contentsOf: url) else { return nil }
        return load(from: data)
    }

    /// The calibration of the shipped build.
    static let shipped = load()
}

/// The offline search over the installed packs (section 5): the keyword list over every passage, the candidate articles, the vector list inside
/// them, one fused ranking, and the cut. Both branches and the fusion are `TimelineSearch`'s own.
struct KnowledgeSearch: Sendable {
    /// Articles taken on from the article stage.
    static let candidateArticles = 10
    /// The keyword list's length, as memory search's keyword branch gives it for the article stage.
    static let keywordLimit = 200
    /// Results returned at most.
    static let maxResults = 3
    /// A passage is returned only between these word counts (section 4).
    static let wordBounds = 20...55

    let store: TimelineStore
    let embedder: QueryEmbedding
    /// The minimum closeness of a result.
    var cut: Double

    /// The ranked list of the candidate articles' passages for `query`, with no cut applied. Throws `noPacks` when no pack is ready.
    func rank(_ query: String) async throws -> KnowledgeRanking {
        let blocks = try await store.readyBlocks()
        guard !blocks.passages.isEmpty else { throw KnowledgeSearchError.noPacks }
        var out = KnowledgeRanking()

        // 1. Keyword list, over every installed passage.
        let matches = SearchQuery.termMatches(query)
        let keyword = try await store.textCandidates(matches: matches, from: nil, to: nil, excluding: [], kind: "passage", limit: Self.keywordLimit)
            .filter { c in blocks.passages.contains { $0.contains(c.seq) } }
        out.keywordRows = keyword.count

        // 2. Candidate articles: the order the keyword list meets them in, fused with the order of their own vectors' closeness.
        let q = try await embedder.embedQuery(query)
        var keywordArticles: [TimelineStore.Candidate] = []
        var seen = Set<Int64>()
        for c in keyword {
            guard let a = try await store.articleNumber(ofPassage: c.seq) else { continue }
            if seen.insert(a).inserted { keywordArticles.append(TimelineStore.Candidate(seq: a, score: 0)) }
        }
        let articleScan = try await store.vectorCandidates(model: embedder.modelID, query: q, from: nil, to: nil, excluding: [], kind: "article", only: blocks.articles)
        out.articlesScanned = articleScan.scanned
        let articles = TimelineSearch.fuse(text: keywordArticles, vector: articleScan.ranked).prefix(Self.candidateArticles).map(\.seq)
        out.candidateArticles = Array(articles)

        // 3. Vector list: the passages of those articles only.
        let ranges = try await store.passageRanges(ofArticles: Array(articles))
        let passageScan = try await store.vectorCandidates(model: embedder.modelID, query: q, from: nil, to: nil, excluding: [], kind: "passage", only: ranges)
        out.passagesScanned = passageScan.scanned

        // 4. One ranked list, both limited to those articles.
        let inside = keyword.filter { c in ranges.contains { $0.contains(c.seq) } }
        out.rows = TimelineSearch.fuse(text: inside, vector: passageScan.ranked).map {
            KnowledgeRow(passage: $0.seq, score: $0.score, textRank: $0.textRank, vectorRank: $0.vectorRank, cosine: $0.cosine)
        }
        return out
    }

    /// A passage's article title and text, nil when it is not sized for a result (under 20 or over 55 words, section 4).
    func resultPassage(_ n: Int64) async throws -> (title: String, text: String)? {
        guard let p = try await store.passage(n), Self.wordBounds.contains(EmbeddingJob.wordCount(p.text)) else { return nil }
        return p
    }

    /// The highest closeness among the rows sized for a result (nil = none): what the cut is fitted against.
    func highestSizedCosine(_ ranking: KnowledgeRanking) async throws -> Float? {
        for row in ranking.rows.filter({ $0.cosine != nil }).sorted(by: { $0.cosine! > $1.cosine! }) {
            if try await resultPassage(row.passage) != nil { return row.cosine }
        }
        return nil
    }

    /// The results: of the rows of the ranked list, the three sized for a result whose closeness reaches the cut, the closest first (a row that
    /// ties keeps its place in the ranked list). Each is judged alone: the keyword branch decides which articles and passages are candidates, not
    /// which of them are returned.
    func search(_ query: String) async throws -> [KnowledgeHit] {
        let ranking = try await rank(query)
        let byCloseness = ranking.rows.compactMap { row in row.cosine.map { (row, $0) } }
            .filter { Double($0.1) >= cut }
            .enumerated().sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map(\.element)
        var out: [KnowledgeHit] = []
        for (row, c) in byCloseness {
            guard let p = try await resultPassage(row.passage) else { continue }
            out.append(KnowledgeHit(passage: row.passage, title: p.title, text: p.text, cosine: c))
            if out.count == Self.maxResults { break }
        }
        return out
    }
}

/// The app's own knowledge file and the search over it, with the search model memory search uses.
enum KnowledgeLive {
    static let store = TimelineStore.knowledge()

    /// Opens the file and finishes what a kill left half done (an install or removal that did not end). Safe to call again.
    static func open() async throws {
        guard !(await store.isOpen) else { return }
        try await store.open()
        try await store.cleanUpInterruptedPacks()
    }

    /// The search with the shipped cut. A cut fitted for another search model or pack format is not used: with none for this app, no result
    /// passes (section 6: the cut belongs to one model and one pack format).
    @MainActor static func search(cut: Double? = nil) -> KnowledgeSearch {
        let shipped = KnowledgeCalibration.shipped.flatMap { $0.isForThisApp ? $0.cut : nil }
        return KnowledgeSearch(store: store, embedder: MemoryEmbedder.shared, cut: cut ?? shipped ?? .infinity)
    }
}

extension KnowledgeLive {
    /// The offline source of `knowledge_search`: the installed packs' results for a question; nil when no pack is installed. Throws on a database or
    /// embedding error.
    @MainActor static func offline(_ query: String) async throws -> [KnowledgeResult]? {
        try await open()
        do {
            return try await search().search(query).map { KnowledgeResult(title: $0.title, text: $0.text) }
        } catch KnowledgeSearchError.noPacks {
            return nil
        }
    }
}
