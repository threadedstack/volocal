import Accelerate
import Foundation

private let logger = VLog.logger("knowledge")

/// One result the tool sends: a page title and one passage of its text.
struct KnowledgeResult: Equatable, Sendable {
    var title: String
    var text: String
}

/// The user's Brave key. It is kept in the Keychain and sent only to Brave.
enum BraveKey {
    static let account = "knowledge.braveKey"
    /// The key, or nil when none is set (or the Keychain cannot be read: the web is then simply not asked).
    static func get(keychain: Keychain = .app) -> String? {
        guard let k = (try? keychain.get(account: account)) ?? nil else { return nil }
        let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    /// An empty string removes the key.
    static func set(_ key: String, keychain: Keychain = .app) throws {
        try keychain.set(key.trimmingCharacters(in: .whitespacesAndNewlines), account: account)
    }
}

/// The committed web cut (`docs/ai/evidence/K01/calibration.json`, copied into the app bundle): the closeness a web result must reach,
/// and the search model it was measured with. The cut is read from the file, never typed into the code.
struct WebCalibration: Decodable, Equatable, Sendable {
    let cut: Double
    let model: String
    let modelVersion: String

    static func load(from data: Data) -> WebCalibration? { try? JSONDecoder().decode(WebCalibration.self, from: data) }
    static func load(bundle: Bundle = .main) -> WebCalibration? {
        guard let url = bundle.url(forResource: "calibration", withExtension: "json", subdirectory: "K01"), let data = try? Data(contentsOf: url) else { return nil }
        return load(from: data)
    }
    static let shipped = load()
}

/// Brave's LLM Context endpoint: one request, one parser, one shaping function (knowledge search plan, section 3).
enum BraveSearch {
    /// How long the request to Brave may take before the packs answer instead. The embedding of the shaping runs after the response and is not inside it.
    static let timeout: TimeInterval = 2
    static let maxPages = 3
    #if DEBUG
    /// The stand-in server's address in checks; nil = Brave.
    nonisolated(unsafe) static var endpointOverride: URL?
    static var endpoint: URL { endpointOverride ?? realEndpoint }
    #else
    static var endpoint: URL { realEndpoint }
    #endif
    private static let realEndpoint = URL(string: "https://api.search.brave.com/res/v1/llm/context")!

    struct Page: Equatable, Sendable {
        var title: String
        var snippets: [String]
    }

    /// Why the web could not answer: the packs answer instead.
    enum Failure: Error, Equatable { case noKey, noCalibration, status(Int), unreadable, timeout, transport(String), embedding }

    /// The request: `GET` with the question, the strict threshold and at most 3 pages; the key travels in the header only.
    static func request(query: String, key: String, endpoint: URL = BraveSearch.endpoint) -> URLRequest {
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: query),
                        URLQueryItem(name: "context_threshold_mode", value: "strict"),
                        URLQueryItem(name: "maximum_number_of_urls", value: String(maxPages))]
        var r = URLRequest(url: c.url!, timeoutInterval: timeout)
        r.httpMethod = "GET"
        r.setValue(key, forHTTPHeaderField: "X-Subscription-Token")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }

    /// The pages of a response (`grounding.generic[]`: `url`, `title`, `snippets[]`), in Brave's order. Nil when the body is not a response.
    static func parse(_ data: Data) -> [Page]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let grounding = root["grounding"] as? [String: Any] else { return nil }
        let generic = grounding["generic"] as? [Any] ?? []
        return generic.prefix(maxPages).compactMap { item in
            guard let p = item as? [String: Any] else { return nil }
            let snippets = (p["snippets"] as? [Any] ?? []).compactMap { $0 as? String }
            return Page(title: (p["title"] as? String) ?? "", snippets: snippets)
        }
    }

    /// Sends one request to Brave through the network gate. Any answer but HTTP 200 with a readable body throws.
    static func fetch(query: String, key: String, send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) async throws -> [Page] {
        do { try NetworkGate.allow(.search) } catch { throw Failure.transport("gate") }
        let req = request(query: query, key: key)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await withTimeout(timeout) { try await send(req) }
        } catch let f as Failure { throw f } catch is CancellationError { throw CancellationError() } catch {
            throw Failure.transport((error as NSError).domain + ":\((error as NSError).code)")
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.unreadable }
        guard http.statusCode == 200 else { throw Failure.status(http.statusCode) }
        guard let pages = parse(data) else { throw Failure.unreadable }
        return pages
    }

    /// The default transport: no cookies, no cache.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()
    static func liveSend(_ r: URLRequest) async throws -> (Data, URLResponse) { try await session.data(for: r) }

    private static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw Failure.timeout }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: Shaping

    /// The vectors of the shared search model: the query as memory search embeds a query, a passage as stored text.
    struct Embedding: Sendable {
        var query: @Sendable (String) async throws -> [Float]
        var passage: @Sendable (String) async throws -> [Float]
    }

    /// Whether a snippet is data, not prose: JSON or table data.
    static func isData(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        if t.hasPrefix("{") || t.hasPrefix("["), (try? JSONSerialization.jsonObject(with: Data(t.utf8))) != nil { return true }
        return t.filter({ $0 == "|" }).count >= 4 || t.filter({ $0 == "\t" }).count >= 4
    }

    /// The results of a response (section 3, "Shaping"): per page, in Brave's order, the passage that holds the most query words;
    /// those under the cut are dropped and the rest are sent closest first.
    static func shape(_ pages: [Page], query: String, cut: Double, embedding: Embedding) async throws -> [KnowledgeResult] {
        let queryTerms = SearchQuery.terms(query)
        var picked: [(page: Int, title: String, text: String)] = []
        for (i, page) in pages.prefix(maxPages).enumerated() {
            var best: (held: Int, text: String)?
            for snippet in page.snippets where !isData(snippet) {
                for p in PassageSplitter.passages(PlainText.clean(snippet)) {
                    let n = PassageSplitter.wordCount(p)
                    guard n >= PassageSplitter.minWords, n <= PassageSplitter.maxWords else { continue }
                    let terms = Set(SearchQuery.terms(p))
                    let held = queryTerms.reduce(0) { $0 + (terms.contains($1) ? 1 : 0) }
                    if held > (best?.held ?? 0) { best = (held, p) }   // the first passage wins a tie
                }
            }
            if let best { picked.append((i, page.title, best.text)) }
        }
        guard !picked.isEmpty else { return [] }
        let q: [Float]
        var scored: [(page: Int, closeness: Float, result: KnowledgeResult)] = []
        do {
            q = try await embedding.query(query)
            for p in picked {
                let v = try await embedding.passage(p.text)
                scored.append((p.page, cosine(q, v), KnowledgeResult(title: p.title, text: p.text)))
            }
        } catch is CancellationError { throw CancellationError() } catch { throw Failure.embedding }
        return scored.filter { Double($0.closeness) >= cut }
            .sorted { $0.closeness != $1.closeness ? $0.closeness > $1.closeness : $0.page < $1.page }
            .map(\.result)
    }

    /// The closeness of two L2-normalised vectors.
    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var d: Float = 0
        vDSP_dotpr(a, 1, b, 1, &d, vDSP_Length(a.count))
        return d
    }
}

/// Plain text out of a web snippet: HTML tags and markdown marks taken out, a link keeps its words and loses its address.
enum PlainText {
    private static func rx(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: o) }
    private static let blockTag = rx("</?(?:br|p|div|li|ul|ol|tr|h[1-6]|blockquote|section|article)\\b[^>]*>", .caseInsensitive)
    private static let tag = rx("</?[A-Za-z][^>]*>|<!--.*?-->", [.dotMatchesLineSeparators])
    private static let image = rx("!\\[([^\\]]*)\\]\\([^)]*\\)")
    private static let link = rx("\\[([^\\]]*)\\]\\([^)]*\\)")
    private static let heading = rx("^[ \\t]*#{1,6}[ \\t]+", .anchorsMatchLines)
    private static let listMark = rx("^[ \\t]*(?:[-*+•]|\\d+[.)])[ \\t]+", .anchorsMatchLines)
    private static let quoteMark = rx("^[ \\t]*>[ \\t]?", .anchorsMatchLines)
    private static let bold = rx("(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1")
    private static let italicStar = rx("(?<![\\w*])\\*(?=\\S)([^*\\n]+?)(?<=\\S)\\*(?![\\w*])")
    private static let italicUnderscore = rx("(?<![\\w_])_(?=\\S)([^_\\n]+?)(?<=\\S)_(?![\\w_])")
    private static let code = rx("`+([^`]*)`+")
    private static let ruler = rx("^[ \\t]*(?:[-*_][ \\t]*){3,}$", .anchorsMatchLines)
    private static let entities: [(String, String)] = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")]

    private static func sub(_ r: NSRegularExpression, _ s: String, _ t: String) -> String {
        r.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: t)
    }

    static func clean(_ raw: String) -> String {
        var s = raw
        s = sub(blockTag, s, "\n")
        s = sub(tag, s, "")
        for (e, r) in entities { s = s.replacingOccurrences(of: e, with: r) }
        s = sub(image, s, "$1")
        s = sub(link, s, "$1")
        s = sub(ruler, s, "")
        s = sub(heading, s, "")
        s = sub(quoteMark, s, "")
        s = sub(listMark, s, "")
        s = sub(bold, s, "$2")
        s = sub(italicStar, s, "$1")
        s = sub(italicUnderscore, s, "$1")
        s = sub(code, s, "$1")
        // One space between words, one line per paragraph.
        return s.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
