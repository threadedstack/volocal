import Network
import XCTest
@testable import Volocal

/// A scripted HTTP server on loopback (NWListener). Each request gets `steps` written in order; `.wait` pauses,
/// `.close` ends the connection. `closedByClient` flips when the client side goes away.
final class LoopbackServer: @unchecked Sendable {
    enum Step { case send(String), wait(Double), close }
    private let listener: NWListener
    private let lock = NSLock()
    private var _requests: [String] = []
    private var _closedByClient = false
    var steps: [Step] = []
    /// When set, the script of a request is chosen from its text (headers and body); otherwise `steps`.
    var stepsFor: (@Sendable (String) -> [Step])?
    private(set) var port: UInt16 = 0

    var requests: [String] { lock.lock(); defer { lock.unlock() }; return _requests }
    var closedByClient: Bool { lock.lock(); defer { lock.unlock() }; return _closedByClient }

    init() throws { listener = try NWListener(using: .tcp, on: .any) }

    func start() async throws {
        listener.newConnectionHandler = { [weak self] c in self?.serve(c) }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            listener.stateUpdateHandler = { st in
                guard !done else { return }
                if case .ready = st { done = true; k.resume() }
                if case .failed(let e) = st { done = true; k.resume(throwing: e) }
            }
            listener.start(queue: .global())
        }
        port = listener.port!.rawValue
    }
    func stop() { listener.cancel() }
    var base: String { "http://127.0.0.1:\(port)" }

    private func serve(_ c: NWConnection) {
        c.start(queue: .global())
        var buf = Data()
        func readRequest() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, _, err in
                if let data { buf.append(data) }
                let text = String(decoding: buf, as: UTF8.self)
                // Complete once the headers are in and, for a request with a body (POST), `Content-Length` bytes followed.
                if let r = text.range(of: "\r\n\r\n"),
                   buf.count >= text.distance(from: text.startIndex, to: r.upperBound)
                       + (text.lowercased().components(separatedBy: "content-length: ").dropFirst().first.flatMap({ Int($0.prefix { $0.isNumber }) }) ?? 0) {
                    lock.lock(); _requests.append(text); lock.unlock()
                    respond(c, text)
                } else if err == nil { readRequest() }
            }
        }
        readRequest()
    }

    private func respond(_ c: NWConnection, _ request: String) {
        // Watch for the client going away while we stream.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [self] _, _, isComplete, err in
            if isComplete || err != nil { lock.lock(); _closedByClient = true; lock.unlock() }
        }
        let script = stepsFor?(request) ?? steps
        Task {
            for s in script {
                switch s {
                case .send(let t): await withCheckedContinuation { k in c.send(content: Data(t.utf8), completion: .contentProcessed { _ in k.resume() }) }
                case .wait(let sec): try? await Task.sleep(for: .seconds(sec))
                case .close: c.cancel(); return
                }
            }
        }
    }

    static func head(_ status: String = "200 OK", type: String = "text/event-stream") -> String {
        "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nConnection: close\r\n\r\n"
    }
    static func chunk(_ content: String? = nil, reasoning: String? = nil, finish: String? = nil) -> String {
        var delta: [String: Any] = [:]
        if let content { delta["content"] = content }
        if let reasoning { delta["reasoning_content"] = reasoning }
        let ch: [String: Any] = ["delta": delta, "finish_reason": finish as Any? ?? NSNull()]
        let d = try! JSONSerialization.data(withJSONObject: ["choices": [ch]])
        return "data: \(String(decoding: d, as: UTF8.self))\n\n"
    }
}

// target: sim
@MainActor
final class RemoteProviderTests: XCTestCase {
    private var server: LoopbackServer!

    override func setUp() async throws {
        server = try LoopbackServer()
        try await server.start()
    }
    override func tearDown() async throws { server.stop() }

    private func provider(apiKey: String = "", type: RemoteServerType = .llamaCpp) -> RemoteOpenAIProvider {
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base; cfg.modelName = "m1"; cfg.apiKey = apiKey; cfg.serverType = type
        return RemoteOpenAIProvider(config: { cfg }, systemPrompt: { "SYS" })
    }

    private func collect(_ p: RemoteOpenAIProvider) async throws -> [LLMEvent] {
        var out: [LLMEvent] = []
        for try await e in p.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: .voiceDefault) { out.append(e) }
        return out
    }

    func testNormalStreamTokensReasoningRequestShapeAndThinkStripping() async throws {
        server.steps = [.send(LoopbackServer.head()),
                        .send(LoopbackServer.chunk(reasoning: "hmm")),
                        .send(": keepalive\r\n\r\n"),
                        .send(LoopbackServer.chunk("<think>x</think>Hello ")),
                        .send(LoopbackServer.chunk("there.", finish: "stop")),
                        .send("data: [DONE]\r\n\r\n"), .close]
        let p = provider(apiKey: "sekret")
        let events = try await collect(p)
        XCTAssertEqual(events, [.reasoning, .token("Hello "), .token("there.")])
        XCTAssertEqual(p.lastStats.tokens, 2)
        XCTAssertEqual(p.lastStats.outcome, "ok")
        let req = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(req.hasPrefix("POST /v1/chat/completions"), "base without /v1 gets it")
        XCTAssertTrue(req.contains("Authorization: Bearer sekret"))
        let body = try XCTUnwrap(req.components(separatedBy: "\r\n\r\n").last?.data(using: .utf8))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["model"] as? String, "m1")
        XCTAssertEqual(obj["stream"] as? Bool, true)
        XCTAssertNotNil(obj["top_k"]); XCTAssertNotNil(obj["min_p"])
        XCTAssertEqual((obj["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool, false)
        let msgs = try XCTUnwrap(obj["messages"] as? [[String: String]])
        XCTAssertEqual(msgs.first, ["role": "system", "content": "SYS"])
        XCTAssertEqual(msgs.last?["content"], "hi")
    }

    func testOpenAIServerTypeOmitsLlamaCppFields() {
        var cfg = RemoteServerConfig(); cfg.serverType = .openAI
        let b = RemoteOpenAIProvider.requestBody(messages: [], params: .voiceDefault, config: cfg, thinkingOff: true)
        XCTAssertNil(b["top_k"]); XCTAssertNil(b["min_p"]); XCTAssertNil(b["chat_template_kwargs"])
        XCTAssertEqual(RemoteOpenAIProvider.normalizeBase("http://h:8080/"), "http://h:8080/v1")
        XCTAssertEqual(RemoteOpenAIProvider.normalizeBase("http://h:8080/v1/"), "http://h:8080/v1")
        XCTAssertNil(RemoteOpenAIProvider.normalizeBase("ftp://h"))
    }

    func testHTTPErrorsMapToReasons() async throws {
        server.steps = [.send(LoopbackServer.head("401 Unauthorized", type: "application/json") + "{\"error\":{\"message\":\"bad key\"}}"), .close]
        do { _ = try await collect(provider()); XCTFail("expected 401") } catch let e as RemoteError {
            XCTAssertEqual(e.reason, "http4xx"); XCTAssertTrue(e.localizedDescription.contains("bad key"))
        }
        server.steps = [.send(LoopbackServer.head("500 Internal Server Error", type: "application/json") + "{\"error\":{\"message\":\"boom\"}}"), .close]
        do { _ = try await collect(provider()); XCTFail("expected 500") } catch let e as RemoteError {
            XCTAssertEqual(e, .http(status: 500, detail: "boom")); XCTAssertEqual(e.reason, "http5xx")
        }
    }

    func testStreamEndingWithoutTerminatorIsTruncated() async throws {
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("Half a rep")), .close]
        let p = provider()
        var got: [LLMEvent] = []
        do {
            for try await e in p.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: .voiceDefault) { got.append(e) }
            XCTFail("expected truncated")
        } catch let e as RemoteError { XCTAssertEqual(e, .truncated) }
        XCTAssertEqual(got, [.token("Half a rep")])
    }

    func testSlowFirstByteTimesOut() async throws {
        server.steps = [.wait(10)]
        let p = provider()
        p.requestTimeout = 1
        do { _ = try await collect(p); XCTFail("expected timeout") } catch let e as RemoteError { XCTAssertEqual(e, .timeout) }
    }

    func testFinishReasonWithoutDoneCompletes() async throws {
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("Ok.", finish: "stop")), .close]
        let ev = try await collect(provider())
        XCTAssertEqual(ev, [.token("Ok.")])
    }

    func testCancelClosesTheSocketWithin500ms() async throws {
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("one ")), .wait(10)]
        let p = provider()
        var it = p.streamResponse(messages: [ChatMessage(role: .user, content: "hi")], params: .voiceDefault).makeAsyncIterator()
        let first = try await it.next()
        XCTAssertEqual(first, .token("one "))
        let t0 = Date()
        p.cancel()
        while !server.closedByClient, Date().timeIntervalSince(t0) < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(server.closedByClient)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5)
    }

    func testStallIsReportedAfterFirstContent() async throws {
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("a ")), .wait(3.2),
                        .send(LoopbackServer.chunk("b.", finish: "stop")), .send("data: [DONE]\n\n"), .close]
        let p = provider()
        var stalls: [RemoteStall] = []
        p.onStall = { stalls.append($0) }
        _ = try await collect(p)
        XCTAssertEqual(stalls, [.suspected, .confirmed, .recovered])
    }
}
