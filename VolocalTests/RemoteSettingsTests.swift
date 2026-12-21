import XCTest
@testable import Volocal

// target: sim
@MainActor
final class RemoteSettingsTests: XCTestCase {
    private var server: LoopbackServer!
    private var store: SettingsStore!

    override func setUp() async throws {
        server = try LoopbackServer()
        try await server.start()
        store = SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("s04-\(UUID().uuidString).json"),
                              keychain: Keychain(service: "s04-test-\(UUID().uuidString)"))
        store.llm.remote.baseURL = server.base
    }
    override func tearDown() async throws { server.stop() }

    private func json(_ status: String, _ body: String) -> [LoopbackServer.Step] {
        [.send(LoopbackServer.head(status, type: "application/json").replacingOccurrences(of: "Connection: close", with: "Content-Length: \(body.utf8.count)\r\nConnection: close")),
         .send(body), .close]
    }

    func testTestButtonShowsLatencyAndModelsThenFailure() async throws {
        let m = RemoteSettingsModel()
        server.steps = json("200 OK", #"{"data":[{"id":"local"}]}"#)
        await m.test(store: store)
        XCTAssertEqual(m.result?.ok, true)
        XCTAssertTrue(m.resultLine?.hasPrefix("Connected in ") == true && m.resultLine?.contains("1 model") == true, m.resultLine ?? "nil")
        XCTAssertEqual(m.models.map(\.id), ["local"])
        server.steps = json("401 Unauthorized", #"{"error":{"message":"bad key"}}"#)
        await m.test(store: store)
        XCTAssertEqual(m.result?.ok, false)
        XCTAssertTrue(m.resultLine?.hasPrefix("Failed after ") == true && m.resultLine?.contains("bad key") == true, m.resultLine ?? "nil")
    }

    func testBadURLIsReportedWithoutSending() async {
        let m = RemoteSettingsModel()
        store.llm.remote.baseURL = "ftp://x"
        XCTAssertNotNil(store.remoteConfigProblem)
        await m.test(store: store)
        XCTAssertEqual(m.result?.reason, "config")
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testFetchModelsFillsPickerAndReportsError() async {
        let m = RemoteSettingsModel()
        server.steps = json("200 OK", #"{"data":[{"id":"a"},{"id":"b","meta":{"n_ctx":2048}}]}"#)
        await m.fetchModels(store: store)
        XCTAssertEqual(m.models.map(\.id), ["a", "b"])
        XCTAssertNil(m.fetchError)
        server.steps = json("500 Internal Server Error", #"{"error":"boom"}"#)
        await m.fetchModels(store: store)
        XCTAssertNotNil(m.fetchError)
    }
}
