import XCTest
@testable import Volocal

final class HFStubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request)
        let (status, headers, body) = Self.handler?(request) ?? (500, [:], Data())
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// target: sim
final class HFClientTests: XCTestCase {
    private func client() -> HFClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HFStubProtocol.self]
        HFStubProtocol.seen = []
        return HFClient(session: URLSession(configuration: cfg), keychain: Keychain(service: "test.hf"))
    }
    private func json(_ s: String) -> Data { Data(s.utf8) }

    func testSearchParsesGGUFSizesAndPaginatesViaLinkHeader() async throws {
        let next = "https://huggingface.co/api/models?search=q&cursor=abc"
        HFStubProtocol.handler = { req in
            if req.url!.absoluteString.contains("cursor=abc") { return (200, [:], self.json(#"[{"id":"b/two","downloads":1,"likes":2,"gated":"manual","tags":[]}]"#)) }
            return (200, ["Link": "<\(next)>; rel=\"next\""], self.json(#"[{"id":"a/one-GGUF","downloads":9,"likes":3,"gated":false,"tags":["gguf"],"gguf":{"total":1942653248,"architecture":"qwen35","context_length":4096}}]"#))
        }
        let c = client()
        let p1 = try await c.search(query: "qwen3", limit: 1)
        XCTAssertEqual(p1.items.first?.gguf?.total, 1942653248)
        XCTAssertEqual(p1.items.first?.gguf?.architecture, "qwen35")
        XCTAssertEqual(p1.nextLink?.absoluteString, next)
        let u = HFStubProtocol.seen[0].url!.absoluteString
        XCTAssertTrue(u.contains("filter=gguf") && u.contains("filter=conversational") && u.contains("limit=1") && u.contains("expand%5B%5D=gguf"), u)
        XCTAssertEqual(HFStubProtocol.seen[0].value(forHTTPHeaderField: "User-Agent"), "Volocal/1.0")
        let p2 = try await c.search(query: "", nextLink: p1.nextLink)
        XCTAssertEqual(p2.items.first?.id, "b/two")
        XCTAssertTrue(p2.items[0].gated, "string gated value (manual) counts as gated")
        XCTAssertNil(p2.nextLink)
    }

    func testNextLinkOnForeignHostOrHTTPIsRejected() {
        XCTAssertNil(HFParse.nextLink(from: #"<https://evil.example/api?x=1>; rel="next""#))
        XCTAssertNil(HFParse.nextLink(from: #"<http://huggingface.co/api?x=1>; rel="next""#))
        XCTAssertNotNil(HFParse.nextLink(from: #"<https://huggingface.co/a>; rel="prev", <https://huggingface.co/b>; rel="next""#))
    }

    func testTreeFiltersShardsAndMMProjAndTakesLFSSizeAndOid() async throws {
        let oid = String(repeating: "ab", count: 32)
        HFStubProtocol.handler = { _ in (200, [:], self.json("""
        [{"type":"directory","path":"sub","size":0},
         {"type":"file","path":"M-Q4_K_M.gguf","size":135,"lfs":{"oid":"\(oid)","size":1157483616}},
         {"type":"file","path":"M-IQ3_XS.gguf","size":135,"lfs":{"oid":"\(oid)","size":900}},
         {"type":"file","path":"Big-Q8_0-00001-of-00003.gguf","size":1,"lfs":{"oid":"\(oid)","size":5}},
         {"type":"file","path":"mmproj-F16.gguf","size":1,"lfs":{"oid":"\(oid)","size":7}},
         {"type":"file","path":"README.md","size":300}]
        """)) }
        let all = try await client().tree(repo: "a/b")
        XCTAssertEqual(all.count, 5, "directory dropped")
        let m = HFParse.selectableModels(all)
        XCTAssertEqual(m.map(\.path), ["M-Q4_K_M.gguf", "M-IQ3_XS.gguf"])
        XCTAssertEqual(m[0].size, 1157483616)
        XCTAssertEqual(m[0].sha256, oid)
        XCTAssertEqual(m.map(\.quant), ["Q4_K_M", "IQ3_XS"])
        XCTAssertEqual(HFFile(path: "Qwen3-1.7B-Q8_0.gguf", size: 1, sha256: nil).quant, "Q8_0")
        XCTAssertEqual(HFFile(path: "x-BF16.gguf", size: 1, sha256: nil).quant, "BF16")
    }

    func testTreeFollowsPaginationAndMergesSizes() async throws {
        HFStubProtocol.handler = { req in
            if req.url!.absoluteString.contains("cursor=2") { return (200, [:], self.json(#"[{"type":"file","path":"b.gguf","size":0}]"#)) }
            return (200, ["Link": #"<https://huggingface.co/api/models/a/b/tree/main?recursive=true&cursor=2>; rel="next""#], self.json(#"[{"type":"file","path":"a.gguf","size":11}]"#))
        }
        let files = try await client().tree(repo: "a/b")
        XCTAssertEqual(files.map(\.path), ["a.gguf", "b.gguf"])
        XCTAssertEqual(HFParse.mergeSizes(files, sizes: ["b.gguf": 22]).map(\.size), [11, 22])
    }

    func testGGUFSpecAndErrors() async throws {
        HFStubProtocol.handler = { _ in (200, [:], self.json(#"{"id":"a/b","gated":false,"gguf":{"total":5,"architecture":"llama","context_length":8192,"chat_template":"{{x}}"}}"#)) }
        let spec = try await client().ggufSpecs(repo: "a/b")
        XCTAssertEqual(spec.info.contextLength, 8192)
        XCTAssertEqual(spec.info.chatTemplate, "{{x}}")
        for (status, expect) in [(404, HFError.notFound), (401, .unauthorized(gated: false)), (403, .unauthorized(gated: true)), (429, .rateLimited(retryAfter: nil)), (503, .http(status: 503, message: "down"))] {
            HFStubProtocol.handler = { _ in (status, [:], self.json(#"{"error":"down"}"#)) }
            do { _ = try await client().tree(repo: "a/b"); XCTFail("expected \(expect)") } catch let e as HFError { XCTAssertEqual(e, expect) }
        }
        do { _ = try await client().tree(repo: "../etc"); XCTFail() } catch let e as HFError { if case .badURL = e {} else { XCTFail("\(e)") } }
        HFStubProtocol.handler = { _ in (200, [:], self.json("{}")) }
        do { _ = try await client().tree(repo: "a/b"); XCTFail() } catch let e as HFError { if case .decoding = e {} else { XCTFail("\(e)") } }
    }

    func testTokenSentOnlyToHuggingFaceHTTPS() async throws {
        HFStubProtocol.handler = { _ in (200, [:], self.json("[]")) }
        let c = client()
        await c.setToken("hf_secret")
        _ = try await c.search(query: "x")
        XCTAssertEqual(HFStubProtocol.seen[0].value(forHTTPHeaderField: "Authorization"), "Bearer hf_secret")
        do { _ = try await c.search(query: "", nextLink: URL(string: "https://evil.example/a")); XCTFail() } catch let e as HFError { if case .badURL = e {} else { XCTFail("\(e)") } }
        XCTAssertEqual(HFStubProtocol.seen.count, 1, "no request left for a foreign host")
    }
}

#if LIVE
final class HFClientLiveTests: XCTestCase {
    func testLiveSearchAndTree() async throws {
        let c = HFClient()
        let page = try await c.search(query: "qwen3 gguf", limit: 3)
        XCTAssertFalse(page.items.isEmpty)
        let files = try await c.models(repo: "bartowski/Qwen_Qwen3.5-2B-GGUF")
        XCTAssertTrue(files.contains { $0.sha256?.count == 64 && $0.size > 1_000_000_000 })
    }
}
#endif
