import XCTest
@testable import Volocal

/// V06: images and frames travel to the remote LLM as OpenAI image parts, and a server without a projector
/// falls back to the local backend. The live tests use the Mac servers `scripts/vision-test-servers.sh up`
/// starts (8091 with the projector, 8092 without); `scripts/device.sh test` starts them for this suite.
// target: sim
@MainActor
final class RemoteVisionTests: XCTestCase {
    private static let host = "http://100.119.72.125"

    private func fixture(_ name: String) throws -> VisionImage {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "png", subdirectory: nil)
                                ?? Bundle(for: Self.self).url(forResource: name, withExtension: "png", subdirectory: "vision"), "fixture \(name)")
        return try XCTUnwrap(VisionImage.load(contentsOf: url))
    }

    private func config(port: Int) -> RemoteServerConfig {
        var c = RemoteServerConfig()
        c.baseURL = "\(Self.host):\(port)/v1"; c.modelName = "local"; c.serverType = .llamaCpp
        return c
    }

    private func params() -> SamplingParams {
        var p = SamplingParams.voiceDefault
        p.maxTokens = 200; p.temperature = 0.1
        return p
    }

    private func remote(port: Int) -> RemoteOpenAIProvider {
        let cfg = config(port: port)
        return RemoteOpenAIProvider(config: { cfg }, systemPrompt: { "You answer very briefly." })
    }

    // MARK: Request shape

    func testRemoteCarriesTheSameSystemTextAndToolBlockAsTheLocalPrompt() throws {
        let look = LookTool().spec
        let composed = PromptComposer.compose()
        let p = RemoteOpenAIProvider(config: { RemoteServerConfig() }, systemPrompt: { composed.full })
        let wired = p.wireMessages([ChatMessage(role: .user, content: "what am I holding?")], tools: [look])
        XCTAssertEqual(wired[0].content, composed.persona + PromptComposer.suffix(composed.suffix, tools: [look.forLocal]),
                       "the system text is composed as the local prompt composes it")
        XCTAssertTrue(wired[0].content.contains("call the look tool first, with no mood tag"))
        let tool = look.forLocal.openAIFunction
        let json = OpenAIToolFormat.json(.array([tool]))
        XCTAssertTrue(json.contains(LookToolText.localDescription), "the local model's tool description")
        XCTAssertTrue(json.contains(#""required":[]"#), "the empty required list the local tool block has")
    }

    func testWireCollapsesOlderImagesToText() throws {
        let red = try fixture("red-circle"), blue = try fixture("blue-square")
        let msgs = [ChatMessage(role: .user, content: "first", images: [red]),
                    ChatMessage(role: .assistant, content: "ok"),
                    ChatMessage(role: .user, content: "second", images: [blue])]
        let wired = remote(port: 8091).wireMessages(msgs).map { RemoteOpenAIProvider.wireMessage($0) }
        XCTAssertEqual(wired[1]["content"] as? String, "(camera image) first")
        XCTAssertEqual((wired[3]["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "image_url" }.count, 1)
    }

    func testBodyShapeOneImageAndSeveralFrames() throws {
        let red = try fixture("red-circle"), blue = try fixture("blue-square")
        let msgs = [ChatMessage(role: .system, content: "SYS"),
                    ChatMessage(role: .user, content: "plain text"),
                    ChatMessage(role: .assistant, content: "ok"),
                    ChatMessage(role: .user, content: "what changed?", images: [red, blue])]
        let body = RemoteOpenAIProvider.requestBody(messages: msgs, params: params(), config: config(port: 1), thinkingOff: true)
        let wire = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(wire[0]["content"] as? String, "SYS")
        XCTAssertEqual(wire[1]["content"] as? String, "plain text", "text-only stays a plain string")
        XCTAssertEqual(wire[2]["content"] as? String, "ok")
        let parts = try XCTUnwrap(wire[3]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[0]["text"] as? String, "what changed?")
        for (i, img) in [red, blue].enumerated() {
            XCTAssertEqual(parts[i + 1]["type"] as? String, "image_url")
            let url = try XCTUnwrap((parts[i + 1]["image_url"] as? [String: Any])?["url"] as? String)
            XCTAssertTrue(url.hasPrefix("data:image/jpeg;base64,"))
            let jpeg = try XCTUnwrap(Data(base64Encoded: String(url.dropFirst("data:image/jpeg;base64,".count))))
            XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "a JPEG")
            XCTAssertEqual(jpeg, img.jpegData(), "frames go out in order, as the cached encoding")
        }
        XCTAssertNotNil(try? JSONSerialization.data(withJSONObject: body), "the whole body serializes")
    }

    func testFramesGoOutAsTheFrameTextThenTheFramesThenTheUsersWords() throws {
        let red = try fixture("red-circle"), blue = try fixture("blue-square")
        let msgs = [ChatMessage(role: .system, content: "SYS"),
                    ChatMessage(role: .user, content: "what changed?", images: [red, blue], frameCount: 2)]
        let body = RemoteOpenAIProvider.requestBody(messages: msgs, params: params(), config: config(port: 1), thinkingOff: true)
        let wire = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(wire[1]["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text", "image_url", "image_url", "text"])
        XCTAssertEqual(parts[0]["text"] as? String, "(these are your own camera frames, oldest first, newest last; answer from what you see in them) ")
        XCTAssertEqual(parts[3]["text"] as? String, "what changed?")
        let one = RemoteOpenAIProvider.wireMessage(ChatMessage(role: .user, content: "x", images: [red], frameCount: 1))
        XCTAssertEqual((one["content"] as? [[String: Any]])?.map { $0["type"] as? String }, ["text", "image_url", "text"])
    }

    func testJPEGIsEncodedOncePerImage() throws {
        let img = try fixture("stop-text")
        let before = JPEGCache.shared.encodes
        let a = try XCTUnwrap(img.jpegData()), b = try XCTUnwrap(img.jpegData())
        XCTAssertEqual(a, b)
        XCTAssertEqual(JPEGCache.shared.encodes - before, 1)
        let tiny = JPEGCache(limitBytes: a.count + 10)
        _ = tiny.data(for: img, quality: 0.8)
        let other = try fixture("blue-square")
        _ = tiny.data(for: other, quality: 0.8)
        XCTAssertEqual(tiny.count, 1, "bounded by bytes: the least recent encoding is evicted")
    }

    // MARK: Live against the Mac server

    private func ask(_ p: RemoteOpenAIProvider, _ messages: [ChatMessage]) async throws -> String {
        var text = ""
        for try await e in p.streamResponse(messages: messages, params: params()) { if case .token(let t) = e { text += t } }
        return text
    }

    func testLiveRedCircle() async throws {
        let answer = try await ask(remote(port: 8091), [ChatMessage(role: .user, content: "What color is the shape? One word.", images: [try fixture("red-circle")])])
        print("[V06] red-circle answer: \(answer)")
        XCTAssertTrue(answer.lowercased().contains("red"), answer)
    }

    func testLiveTwoFramesChange() async throws {
        let msgs = [ChatMessage(role: .user, content: "These are two camera frames, oldest first. What changed between the two images?",
                                images: [try fixture("red-circle"), try fixture("blue-square")])]
        let answer = try await ask(remote(port: 8091), msgs)
        print("[V06] two-frames answer: \(answer)")
        let a = answer.lowercased()
        XCTAssertTrue(a.contains("red") && a.contains("blue"), answer)
    }

    /// A server without a projector rejects the image (an HTTP error before any content): the router answers from the
    /// local backend, which is handed the same images.
    func testServerWithoutProjectorFallsBackLocalWithImages() async throws {
        let red = try fixture("red-circle")
        let local = CapturingLocal()
        let remote = remote(port: 8092)
        let router = LLMRouter(local: local, makeRemote: { remote }, mode: { .remotePreferredWithLocalFallback }, firstContentBudget: { 20 })
        router.hedgeDelay = 30
        router.setStatus = { _, _ in }
        router.hooks = RouteHooks(settle: { _ in }, segmentsBegun: { 0 }, peekPrefix: { "" }, commitPrefix: { "" }, audioNearlyDrained: { true })
        var ev: [LLMEvent] = []
        for try await e in router.streamResponse(messages: [ChatMessage(role: .user, content: "What color is the shape? One word.", images: [red])], params: params()) { ev.append(e) }
        let text = ev.compactMap { if case .token(let t) = $0 { return t } else { return nil } }.joined()
        print("[V06] fallback route=\(router.lastRoute) reason=\(router.lastFallbackReason ?? "-") local answer=\(text)")
        XCTAssertTrue(router.lastFallbackReason?.hasPrefix("http") ?? false, "llama-server answers HTTP 500 \"image input is not supported\"; got \(router.lastFallbackReason ?? "nil")")
        XCTAssertEqual(router.lastRoute, "local(fallback)")
        XCTAssertEqual(text, "red")
        XCTAssertEqual(local.seen.count, 1)
        XCTAssertEqual(local.seen.first?.last?.images.map(\.id), [red.id], "the local backend gets the same image")
    }
}

/// Local backend that records the messages it is given and answers "red".
@MainActor
private final class CapturingLocal: RoutableLocal {
    nonisolated var backendID: String { "local" }
    var isReady = true
    var supportsHedge = false
    var seen: [[ChatMessage]] = []
    func cancel() {}
    func cancelWarm() {}
    func finishWarm() async {}
    func warm(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String?) {}
    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        seen.append(messages)
        return AsyncThrowingStream { $0.yield(.token("red")); $0.finish() }
    }
    func streamContinuation(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec], prefix: String) -> AsyncThrowingStream<LLMEvent, Error> {
        seen.append(messages)
        return AsyncThrowingStream { $0.yield(.token("red")); $0.finish() }
    }
}
