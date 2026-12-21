import XCTest
@testable import Volocal

// target: sim
@MainActor
final class RemoteDiagnosticsTests: XCTestCase {
    private var server: LoopbackServer!

    override func setUp() async throws {
        server = try LoopbackServer()
        try await server.start()
    }
    override func tearDown() async throws { server.stop() }

    private func cfg(_ base: String? = nil, key: String = "") -> RemoteServerConfig {
        var c = RemoteServerConfig()
        c.baseURL = base ?? server.base; c.modelName = "local"; c.apiKey = key
        return c
    }

    private func json(_ status: String, _ body: String) -> [LoopbackServer.Step] {
        [.send(LoopbackServer.head(status, type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: \(body.utf8.count)\r\nConnection: close")),
         .send(body), .close]
    }

    private let llamaList = #"{"object":"list","data":[{"id":"local","object":"model","meta":{"n_ctx":4096,"n_ctx_train":40960}}]}"#

    func testOkParsesModelsAndContextAndSendsKey() async throws {
        server.steps = json("200 OK", llamaList)
        let r = await RemoteDiagnostics.testConnection(config: cfg(key: "k1"))
        XCTAssertTrue(r.ok); XCTAssertNil(r.error)
        XCTAssertEqual(r.modelCount, 1)
        XCTAssertEqual(r.models, [RemoteModelInfo(id: "local", nCtx: 4096, nCtxTrain: 40960)])
        XCTAssertEqual(r.modelListed, true)
        let req = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(req.hasPrefix("GET /v1/models"), "a base without a path gets /v1")
        XCTAssertTrue(req.contains("Authorization: Bearer k1"))
    }

    func testUnauthorized404AndWrongBody() async throws {
        server.steps = json("401 Unauthorized", #"{"error":{"message":"bad key"}}"#)
        var r = await RemoteDiagnostics.testConnection(config: cfg())
        XCTAssertFalse(r.ok); XCTAssertEqual(r.reason, "http4xx"); XCTAssertTrue(r.error?.contains("bad key") == true)
        server.steps = json("404 Not Found", #"{"error":"nope"}"#)
        r = await RemoteDiagnostics.testConnection(config: cfg())
        XCTAssertFalse(r.ok); XCTAssertEqual(r.reason, "http4xx"); XCTAssertTrue(r.error?.contains("404") == true)
        server.steps = json("200 OK", "<html>hi</html>")
        r = await RemoteDiagnostics.testConnection(config: cfg())
        XCTAssertFalse(r.ok); XCTAssertEqual(r.reason, "server")
    }

    func testUnreachableClosedPort() async throws {
        let dead = try LoopbackServer(); try await dead.start(); let base = dead.base; dead.stop()
        try await Task.sleep(for: .milliseconds(100))
        let r = await RemoteDiagnostics.testConnection(config: cfg(base))
        XCTAssertFalse(r.ok); XCTAssertEqual(r.reason, "network")
    }

    func testTimeout() async throws {
        server.steps = [.wait(5)]
        let r = await RemoteDiagnostics.testConnection(config: cfg(), timeout: 0.5)
        XCTAssertFalse(r.ok); XCTAssertEqual(r.reason, "timeout"); XCTAssertLessThan(r.latencyMs, 3000)
    }

    func testProbeFailureFailsTheTest() async throws {
        server.steps = json("200 OK", llamaList)
        let ok = await RemoteDiagnostics.testConnection(config: cfg())
        XCTAssertTrue(ok.ok)
        // Second connection serves the probe: a 500 makes the whole test fail while the list worked.
        server.steps = json("500 Internal Server Error", #"{"error":{"message":"boom"}}"#)
        do { try await RemoteDiagnostics.probeCompletion(config: cfg()); XCTFail("should throw") }
        catch { XCTAssertEqual((error as? RemoteError)?.reason, "http5xx") }
    }

    func testConfigValidationAndKeyUnavailableSendNothing() async throws {
        for bad in ["", "ftp://h/v1", "localhost:8080", "http://"] {
            let r = await RemoteDiagnostics.testConnection(config: cfg(bad))
            XCTAssertFalse(r.ok, bad); XCTAssertEqual(r.reason, "config", bad)
        }
        XCTAssertNil(RemoteDiagnostics.validate(cfg("http://100.119.72.125:8080/v1/")))
        let r = await RemoteDiagnostics.testConnection(config: cfg(), keyError: "keychain read failed: -25308")
        XCTAssertEqual(r.reason, "keychain")
        XCTAssertTrue(server.requests.isEmpty, "nothing may reach the network")
    }

    func testProviderRefusesToSendWhileKeyUnavailable() async throws {
        var c = cfg()
        c.apiKey = ""
        let p = RemoteOpenAIProvider(config: { c }, systemPrompt: { "S" }, keyError: { "keychain read failed: -25308" })
        XCTAssertFalse(p.isReady)
        do {
            for try await _ in p.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: .voiceDefault) {}
            XCTFail("should throw")
        } catch { XCTAssertEqual(error as? RemoteError, .keyUnavailable("keychain read failed: -25308")) }
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(p.lastStats.outcome, "keychain")
    }

    func testParseOllamaStyleList() {
        let m = RemoteDiagnostics.parseModels(Data(#"{"models":[{"name":"a:1b","model":"a:1b"}]}"#.utf8))
        XCTAssertEqual(m, [RemoteModelInfo(id: "a:1b")])
        XCTAssertNil(RemoteDiagnostics.parseModels(Data("nope".utf8)))
    }
}
