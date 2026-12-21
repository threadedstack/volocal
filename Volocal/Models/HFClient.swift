import Foundation

/// D02: HuggingFace Hub client (search, repo tree, GGUF metadata). The optional token lives in the Keychain
/// (`hf_token`) and is attached only to https requests whose host is exactly `huggingface.co`.
actor HFClient {
    static let shared = HFClient()
    static let host = "huggingface.co"
    static let userAgent = "Volocal/1.0"
    static let tokenAccount = "hf_token"
    private static let log = VLog.logger("hf")

    private let session: URLSession
    private let keychain: Keychain
    private var tokenOverride: String??

    init(session: URLSession? = nil, keychain: Keychain = .app) {
        if let session { self.session = session } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 20
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg, delegate: RedirectGuard(), delegateQueue: nil)
        }
        self.keychain = keychain
    }

    static func isTrusted(_ url: URL) -> Bool { url.scheme == "https" && url.host?.lowercased() == host }

    /// Tests inject a token without touching the Keychain.
    func setToken(_ t: String?) { tokenOverride = .some(t) }

    private func token() -> String? {
        if let o = tokenOverride { return o }
        let t = (try? keychain.get(account: Self.tokenAccount)) ?? nil
        return (t?.isEmpty == false) ? t : nil
    }

    // MARK: requests

    static func searchURL(query: String, filter: String = "gguf,conversational", sort: String = "downloads", limit: Int = 20) -> URL {
        var c = URLComponents(string: "https://\(host)/api/models")!
        var items: [URLQueryItem] = []
        if !query.trimmingCharacters(in: .whitespaces).isEmpty { items.append(.init(name: "search", value: query)) }
        for f in filter.split(separator: ",") { items.append(.init(name: "filter", value: String(f))) }
        items.append(.init(name: "sort", value: sort))
        items.append(.init(name: "limit", value: String(max(1, min(limit, 100)))))
        for e in ["gguf", "downloads", "likes", "tags", "gated", "lastModified"] { items.append(.init(name: "expand[]", value: e)) }
        c.queryItems = items
        // URLComponents leaves `[]` literal; HF accepts it encoded or not, encode for strictness.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "[]", with: "%5B%5D")
        return c.url!
    }

    static func treeURL(repo: String) -> URL { URL(string: "https://\(host)/api/models/\(repo)/tree/main?recursive=true")! }
    static func specURL(repo: String) -> URL { URL(string: "https://\(host)/api/models/\(repo)?expand%5B%5D=gguf&expand%5B%5D=gated")! }

    private static func validRepo(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0 != ".." && $0.unicodeScalars.allSatisfy(ok.contains) }
    }

    private func get(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        guard Self.isTrusted(url) else { throw HFError.badURL(url.absoluteString) }
        do { try NetworkGate.allow(.download) } catch { throw HFError.offline }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let t = token() { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        let t0 = ContinuousClock.now
        let label = url.path + (url.query.map { "?" + $0.prefix(80) } ?? "")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw HFError.transport("no HTTP response") }
            let ms = Self.ms(since: t0)
            Self.log.info("GET \(label) \(http.statusCode) \(ms) ms bytes=\(data.count)")
            try Self.check(http, data)
            return (data, http)
        } catch let e as HFError {
            throw e
        } catch let e as URLError {
            Self.log.warning("GET \(label) failed \(e.code.rawValue) \(Self.ms(since: t0)) ms")
            if e.code == .notConnectedToInternet || e.code == .dataNotAllowed { throw HFError.offline }
            throw HFError.transport(e.localizedDescription)
        }
    }

    private static func ms(since t: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - t
        return Int(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    static func check(_ http: HTTPURLResponse, _ data: Data) throws {
        switch http.statusCode {
        case 200..<300: return
        case 401: throw HFError.unauthorized(gated: false)
        case 403: throw HFError.unauthorized(gated: true)
        case 404: throw HFError.notFound
        case 429: throw HFError.rateLimited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        default: throw HFError.http(status: http.statusCode, message: HFParse.errorMessage(data))
        }
    }

    // MARK: API

    /// One page of search results. Pass the previous page's `nextLink` to continue; `query`/`sort`/`limit` are then ignored.
    func search(query: String, filter: String = "gguf,conversational", sort: String = "downloads", limit: Int = 20, nextLink: URL? = nil) async throws -> HFSearchPage {
        let url = nextLink ?? Self.searchURL(query: query, filter: filter, sort: sort, limit: limit)
        let (data, http) = try await get(url)
        return try HFParse.search(data, linkHeader: http.value(forHTTPHeaderField: "Link"))
    }

    /// All files of a repo (follows tree pagination). Includes sizes and LFS sha256.
    func tree(repo: String) async throws -> [HFFile] {
        guard Self.validRepo(repo) else { throw HFError.badURL("repo \(repo)") }
        var files: [HFFile] = []
        var url: URL? = Self.treeURL(repo: repo)
        var pages = 0
        while let u = url, pages < 20 {
            let (data, http) = try await get(u)
            files += try HFParse.tree(data)
            url = HFParse.nextLink(from: http.value(forHTTPHeaderField: "Link"))
            pages += 1
        }
        return files
    }

    /// Selectable GGUF model files of a repo: no shards, no mmproj, each with size, sha256 and quant.
    func models(repo: String) async throws -> [HFFile] { HFParse.selectableModels(try await tree(repo: repo)) }

    func ggufSpecs(repo: String) async throws -> HFGGUFSpec {
        guard Self.validRepo(repo) else { throw HFError.badURL("repo \(repo)") }
        let (data, _) = try await get(Self.specURL(repo: repo))
        return try HFParse.ggufSpec(data)
    }
}

/// Never forwards credentials to another host or scheme on a redirect.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, HFClient.isTrusted(url) else {
            var r = request
            r.setValue(nil, forHTTPHeaderField: "Authorization")
            completionHandler(r)
            return
        }
        completionHandler(request)
    }
}
