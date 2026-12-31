import XCTest
@testable import Volocal

/// V04c: tool calling over the OpenAI API. Request and history shape (golden), streamed `tool_calls` deltas through
/// a loopback server, the router threading `tools` through every path, and the live Mac server (llama-server
/// `--jinja`, Volocal v5): exact argument round trip, a parallel step, and the `look` phrase sets.
/// `scripts/device.sh test` starts the Mac servers (8091) for this suite.
// target: sim
@MainActor
final class RemoteToolTests: XCTestCase {
    private static let host = "http://100.119.72.125"

    // MARK: Test tools

    static let echoSpec = ToolSpec(
        name: "echo_args", description: "Echo the arguments back exactly. Use it whenever the user asks you to echo values.",
        schema: ToolSchema(fields: [ToolField(name: "text", kind: .string, help: "the text"),
                                    ToolField(name: "count", kind: .int, help: "how many"),
                                    ToolField(name: "loud", kind: .bool, required: false)],
                           bodyHelp: "the code"))
    static let weatherSpec = ToolSpec(name: "get_weather", description: "Get the current weather in a city.",
                                      schema: ToolSchema(fields: [ToolField(name: "city", kind: .string, help: "the city name")]))
    static let timeSpec = ToolSpec(name: "get_time", description: "Get the current local time in a city.",
                                   schema: ToolSchema(fields: [ToolField(name: "city", kind: .string, help: "the city name")]))
    /// The look tool as the app offers it (`LookTool`): the request carries its on-device wording (`ToolSpec.forLocal`).
    static let lookSpec = LookTool().spec

    private func params(max: Int = 200) -> SamplingParams {
        var p = SamplingParams.voiceDefault
        p.maxTokens = max; p.temperature = 0.1; p.seed = 7
        return p
    }

    private func provider(base: String, system: String = "You are a helpful voice assistant. Keep answers short.") -> RemoteOpenAIProvider {
        var cfg = RemoteServerConfig()
        cfg.baseURL = base; cfg.modelName = "local"; cfg.serverType = .llamaCpp
        return RemoteOpenAIProvider(config: { cfg }, systemPrompt: { system })
    }

    private func steps(_ p: RemoteOpenAIProvider, _ messages: [ChatMessage], tools: [ToolSpec], max: Int = 200) async throws -> (text: String, calls: [[ToolCall]]) {
        var text = "", calls: [[ToolCall]] = []
        for try await e in p.streamResponse(messages: messages, params: params(max: max), tools: tools) {
            switch e {
            case .token(let t): text += t
            case .toolCalls(let c): calls.append(c)
            default: break
            }
        }
        return (text, calls)
    }

    private func image() -> VisionImage { VisionImage(width: 1, height: 1, rgb: Data([255, 0, 0])) }

    // MARK: Request and history shape

    func testToolDefinitionsGolden() {
        let json = OpenAIToolFormat.json(.array(OpenAIToolFormat().templateTools([Self.echoSpec, ToolSpec(name: "look", description: "Take a picture.", schema: .none)])))
        XCTAssertEqual(json, #"[{"type":"function","function":{"name":"echo_args","description":"Echo the arguments back exactly. Use it whenever the user asks you to echo values.","parameters":{"type":"object","properties":{"text":{"type":"string","description":"the text"},"count":{"type":"integer","description":"how many"},"loud":{"type":"boolean"},"body":{"type":"string","description":"the code"}},"required":["text","count"]}}},{"type":"function","function":{"name":"look","description":"Take a picture.","parameters":{"type":"object","properties":{}}}}]"#)
    }

    func testNestedKindsBecomeJSONSchema() {
        let spec = ToolSpec(name: "t", description: "d", schema: ToolSchema(fields: [
            ToolField(name: "mode", kind: .enum(["a", "b"])),
            ToolField(name: "xs", kind: .array(.number), required: false),
            ToolField(name: "o", kind: .object([ToolField(name: "k", kind: .int)]), required: false)]))
        let json = OpenAIToolFormat.json(OpenAIToolFormat().templateTools([spec])[0])
        XCTAssertTrue(json.contains(#""mode":{"type":"string","enum":["a","b"]}"#), json)
        XCTAssertTrue(json.contains(#""xs":{"type":"array","items":{"type":"number"}}"#), json)
        XCTAssertTrue(json.contains(#""o":{"type":"object","properties":{"k":{"type":"integer"}},"required":["k"]}"#), json)
        XCTAssertTrue(json.hasSuffix(#""required":["mode"]}}}"#), json)
    }

    private var history: [ChatMessage] {
        let call1 = ToolCall(id: "call_1", name: "echo_args", args: [ToolArg(key: "text", value: .string("a\"b")), ToolArg(key: "count", value: .int(2))], body: "x\ny")
        let call2 = ToolCall(id: "call_2", name: "get_time", args: [ToolArg(key: "city", value: .string("Tokyo"))])
        return [ChatMessage(role: .user, content: "hi"),
                ChatMessage(role: .assistant, content: "", toolCalls: [call1, call2]),
                ChatMessage(role: .tool, content: "ok", toolCallID: "call_1"),
                ChatMessage(role: .tool, content: "09:00", toolCallID: "call_2"),
                ChatMessage(role: .assistant, content: "Done."),
                ChatMessage(role: .user, content: "thanks")]
    }

    func testHistoryWireShape() throws {
        let wire = history.map { RemoteOpenAIProvider.wireMessage($0) }
        XCTAssertEqual(wire[0]["content"] as? String, "hi")
        let step = wire[1]
        XCTAssertEqual(step["role"] as? String, "assistant")
        let calls = try XCTUnwrap(step["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0]["id"] as? String, "call_1")
        XCTAssertEqual(calls[0]["type"] as? String, "function")
        let fn = try XCTUnwrap(calls[0]["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "echo_args")
        XCTAssertEqual(fn["arguments"] as? String, #"{"text":"a\"b","count":2,"body":"x\ny"}"#, "a JSON string, keys in the order written, body last")
        XCTAssertEqual((calls[1]["function"] as? [String: Any])?["arguments"] as? String, #"{"city":"Tokyo"}"#)
        XCTAssertEqual(wire[2] as NSDictionary, ["role": "tool", "tool_call_id": "call_1", "content": "ok"] as NSDictionary)
        XCTAssertEqual(wire[3] as NSDictionary, ["role": "tool", "tool_call_id": "call_2", "content": "09:00"] as NSDictionary)
        XCTAssertEqual(wire[4]["content"] as? String, "Done.")
        XCTAssertNil(wire[4]["tool_calls"])
    }

    func testRequestBodyCarriesToolsAndParallelFlag() throws {
        var cfg = RemoteServerConfig(); cfg.baseURL = "http://x:1/v1"; cfg.modelName = "m"; cfg.serverType = .llamaCpp
        let none = RemoteOpenAIProvider.requestBody(messages: history, params: params(), config: cfg, thinkingOff: true)
        XCTAssertNil(none["tools"]); XCTAssertNil(none["parallel_tool_calls"], "no tools: neither field is sent")
        let tools = OpenAIToolFormat().templateTools([Self.echoSpec, Self.weatherSpec])
        let withTools = RemoteOpenAIProvider.requestBody(messages: history, params: params(), config: cfg, thinkingOff: true, tools: tools)
        XCTAssertEqual(withTools["parallel_tool_calls"] as? Bool, true)
        XCTAssertEqual((withTools["tools"] as? [[String: Any]])?.count, 2)
        let data = try XCTUnwrap(RemoteOpenAIProvider.encode(withTools, tools: tools))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains(#","tools":[{"type":"function","function":{"name":"echo_args""#), "tools are written from the ordered values: \(text.suffix(300))")
        XCTAssertTrue(text.contains(#""properties":{"text":{"type":"string","description":"the text"},"count":"#), "parameter order kept")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((obj["messages"] as? [Any])?.count, 6)
        XCTAssertEqual(obj["parallel_tool_calls"] as? Bool, true)
    }

    func testResultImagesRideOnTheNextUserMessage() {
        let f = OpenAIToolFormat()
        let img = image()
        let own = VisionImage(width: 1, height: 1, rgb: Data([0, 0, 255]))
        let call = ToolCall(id: "c1", name: "look")
        // Results last: a user message carries the image so the reply can see it.
        let ending = f.place([ChatMessage(role: .user, content: "what is this?"), ChatMessage(role: .assistant, content: "", toolCalls: [call]),
                              ChatMessage(role: .tool, content: "ok", images: [img], toolCallID: "c1")])
        XCTAssertEqual(ending.map(\.role), [.user, .assistant, .tool, .user])
        XCTAssertTrue(ending[2].images.isEmpty)
        XCTAssertEqual(ending[3].images.map(\.id), [img.id])
        XCTAssertEqual(ending[3].content, OpenAIToolFormat.imageCarrierText)
        // A user message follows: the image goes first on it, before its own.
        let next = f.place([ChatMessage(role: .tool, content: "ok", images: [img], toolCallID: "c1"), ChatMessage(role: .user, content: "and?", images: [own])])
        XCTAssertEqual(next.count, 2)
        XCTAssertEqual(next[1].images.map(\.id), [img.id, own.id])
        // No tool images: untouched.
        let plain = [ChatMessage(role: .user, content: "hi")]
        XCTAssertEqual(f.place(plain), plain)
        // Through the wire: the result is a content-part message with image_url.
        let wired = provider(base: "http://x:1/v1").wireMessages(ending).map { RemoteOpenAIProvider.wireMessage($0) }
        XCTAssertEqual(wired.last?["role"] as? String, "user")
        XCTAssertEqual((wired.last?["content"] as? [[String: Any]])?.last?["type"] as? String, "image_url")
    }

    func testOrderedJSON() throws {
        let src = #"{"b":1,"a":[true,null,2.5,"é\n"],"c":{"z":-3,"y":"x\"y"},"d":1e2}"#
        let v = try XCTUnwrap(OpenAIToolFormat.parseJSON(src))
        guard case .object(let o) = v else { return XCTFail() }
        XCTAssertEqual(o.map(\.key), ["b", "a", "c", "d"], "key order kept")
        XCTAssertEqual(o[0].value, .int(1))
        XCTAssertEqual(o[1].value, .array([.bool(true), .null, .number(2.5), .string("é\n")]))
        XCTAssertEqual(o[3].value, .number(100))
        XCTAssertEqual(OpenAIToolFormat.json(.object([ToolArg(key: "k", value: .string("é\u{1}\n"))])), #"{"k":"é\u0001\n"}"#)
        XCTAssertNil(OpenAIToolFormat.parseJSON(#"{"a":1"#))
        XCTAssertNil(OpenAIToolFormat.parseJSON(#"{"a":1} trailing"#))
        XCTAssertNil(OpenAIToolFormat.parseJSON("not json"))
        XCTAssertEqual(OpenAIToolFormat.parseJSON(#""😀""#), .string("😀"))
    }

    // MARK: Streamed tool_calls through a loopback server

    private func sse(_ delta: [String: Any], finish: String? = nil) -> String {
        let ch: [String: Any] = ["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]
        let d = try! JSONSerialization.data(withJSONObject: ["choices": [ch]])
        return "data: \(String(decoding: d, as: UTF8.self))\n\n"
    }
    private func tc(_ index: Int, id: String? = nil, name: String? = nil, args: String) -> [String: Any] {
        var fn: [String: Any] = ["arguments": args]
        if let name { fn["name"] = name }
        var o: [String: Any] = ["index": index, "function": fn]
        if let id { o["id"] = id; o["type"] = "function" }
        return o
    }

    /// The fixture of llama-server's stream for two parallel calls: ids and names first, arguments in pieces, calls interleaved.
    private var parallelFixture: String {
        sse(["role": "assistant", "content": NSNull()]) +
        sse(["tool_calls": [tc(0, id: "call_w", name: "get_weather", args: "")]]) +
        sse(["tool_calls": [tc(0, args: "{\"ci")]]) +
        sse(["tool_calls": [tc(1, id: "call_t", name: "get_time", args: "")]]) +
        sse(["tool_calls": [tc(1, args: "{\"city\":")]]) +
        sse(["tool_calls": [tc(0, args: "ty\":\"Par")]]) +
        sse(["tool_calls": [tc(0, args: "is\"}")]]) +
        sse(["tool_calls": [tc(1, args: "\"Tokyo\"}")]]) +
        sse([:], finish: "tool_calls") + "data: [DONE]\n\n"
    }

    private func serve(_ body: String, pieces: Int = 23) async throws -> LoopbackServer {
        let s = try LoopbackServer()
        try await s.start()
        var chunks = [LoopbackServer.Step.send(LoopbackServer.head())]
        var rest = Substring(body)
        while !rest.isEmpty { let n = rest.index(rest.startIndex, offsetBy: min(pieces, rest.count)); chunks.append(.send(String(rest[..<n]))); rest = rest[n...] }
        s.steps = chunks + [.close]
        return s
    }

    func testStreamedParallelCallsBecomeOneToolCallsEvent() async throws {
        let s = try await serve(parallelFixture)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), history, tools: [Self.weatherSpec, Self.timeSpec])
        XCTAssertEqual(r.text, "")
        XCTAssertEqual(r.calls.count, 1, "one step, one event")
        let calls = r.calls[0]
        XCTAssertEqual(calls.map(\.name), ["get_weather", "get_time"])
        XCTAssertEqual(calls.map(\.id), ["call_w", "call_t"])
        XCTAssertEqual(calls[0].args, [ToolArg(key: "city", value: .string("Paris"))])
        XCTAssertEqual(calls[1].args, [ToolArg(key: "city", value: .string("Tokyo"))])
        XCTAssertNil(calls[0].invalidArguments)
        // What went out: tools, the parallel flag and the tool history in the request.
        let req = try XCTUnwrap(s.requests.first)
        XCTAssertTrue(req.contains(#""parallel_tool_calls":true"#))
        XCTAssertTrue(req.contains(#""name":"get_weather""#) && req.contains(#""name":"get_time""#))
        XCTAssertTrue(req.contains(#""tool_call_id":"call_1""#))
        XCTAssertTrue(req.contains(#""arguments":"{\"text\":\"a\\\"b\",\"count\":2,\"body\":\"x\\ny\"}""#), "arguments string, escaped, in order")
    }

    func testStreamSplitAtEveryPieceSize() async throws {
        for n in [1, 5, 64, 4096] {
            let s = try await serve(parallelFixture, pieces: n)
            let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec, Self.timeSpec])
            s.stop()
            XCTAssertEqual(r.calls.first?.map(\.name), ["get_weather", "get_time"], "pieces of \(n) bytes")
            XCTAssertEqual(r.calls.first?[0].arg("city"), .string("Paris"))
        }
    }

    func testTextBeforeCallsIsStillSpokenAndBodyIsExtracted() async throws {
        let fixture = sse(["content": "Sure. "]) +
            sse(["tool_calls": [tc(0, id: "c9", name: "echo_args", args: #"{"text":"hello world","count":3,"body":"if (a[0]) {\n  go()\n}"}"#)]]) +
            sse([:], finish: "tool_calls") + "data: [DONE]\n\n"
        let s = try await serve(fixture)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.echoSpec])
        XCTAssertEqual(r.text, "Sure. ")
        let c = try XCTUnwrap(r.calls.first?.first)
        XCTAssertEqual(c.args, [ToolArg(key: "text", value: .string("hello world")), ToolArg(key: "count", value: .int(3))])
        XCTAssertEqual(c.body, "if (a[0]) {\n  go()\n}")
    }

    func testInvalidArgumentsAreFlaggedNotFatal() async throws {
        let fixture = sse(["tool_calls": [tc(0, id: "bad", name: "get_weather", args: #"{"city": "Par"#)]]) +
            sse(["tool_calls": [tc(1, id: "ok", name: "get_time", args: "")]]) +
            sse([:], finish: "tool_calls") + "data: [DONE]\n\n"
        let s = try await serve(fixture)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec, Self.timeSpec])
        let calls = try XCTUnwrap(r.calls.first)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].invalidArguments, #"{"city": "Par"#, "the raw text is kept for the error result")
        XCTAssertEqual(calls[1].args, [], "an empty argument string is a call with no arguments")
        XCTAssertNil(calls[1].invalidArguments)
    }

    func testTruncatedStreamWithPartialCallsIsAFailureNotACall() async throws {
        let s = try await serve(sse(["tool_calls": [tc(0, id: "c", name: "get_weather", args: #"{"ci"#)]]))
        defer { s.stop() }
        let p = provider(base: s.base)
        do { _ = try await steps(p, [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec]); XCTFail("expected a truncated error") }
        catch { XCTAssertEqual((error as? RemoteError)?.reason, "truncated") }
    }

    // MARK: Cut-off steps, slow call streams, odd servers

    private func finish(_ reason: String?) -> String { sse([:], finish: reason) }
    private let done = "data: [DONE]\n\n"
    private var oneCall: String { sse(["tool_calls": [tc(0, id: "c1", name: "get_weather", args: #"{"city":"Rome"}"#)]]) }

    func testStopWithCallsStillDeliversThem() async throws {
        let s = try await serve(oneCall + finish("stop") + done)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec])
        XCTAssertEqual(r.calls.first?.map(\.name), ["get_weather"])
    }

    func testLengthDropsPartialCallsButKeepsText() async throws {
        let s = try await serve(sse(["content": "Let me check. "]) + oneCall + finish("length") + done)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec])
        XCTAssertEqual(r.text, "Let me check. ")
        XCTAssertTrue(r.calls.isEmpty, "a cut-off step never yields calls")
    }

    func testLengthWithOnlyCallsFailsAsTruncated() async throws {
        let s = try await serve(oneCall + finish("length") + done)
        defer { s.stop() }
        do { _ = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec]); XCTFail("expected truncated") }
        catch { XCTAssertEqual((error as? RemoteError)?.reason, "truncated") }
    }

    func testDoneWithoutFinishReasonDropsCalls() async throws {
        let s = try await serve(oneCall + done)
        defer { s.stop() }
        do { _ = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec]); XCTFail("expected truncated") }
        catch { XCTAssertEqual((error as? RemoteError)?.reason, "truncated") }
    }

    func testContentAfterACallIsStillText() async throws {
        let s = try await serve(oneCall + sse(["content": "Checking."]) + finish("tool_calls") + done)
        defer { s.stop() }
        let r = try await steps(provider(base: s.base), [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec])
        XCTAssertEqual(r.text, "Checking.")
        XCTAssertEqual(r.calls.first?.count, 1)
    }

    func testAccumulatorEdgeCases() {
        var a = OpenAIToolCallAccumulator()
        // No index: a new id starts a new call, id-less pieces continue the last one; the name is taken once.
        a.add([["id": "a", "function": ["name": "get_weather", "arguments": "{\"ci"]]])
        a.add([["function": ["name": "get_weather", "arguments": "ty\":\"X\"}"]]])
        a.add([["id": "b", "function": ["name": "get_time", "arguments": "null"]]])
        var c2 = OpenAIToolCallAccumulator()
        c2.add([["index": 7, "id": "n", "function": ["arguments": "{}"]]])           // no name: dropped
        c2.add([["index": 8, "id": "o", "function": ["name": "get_time", "arguments": ["city": "Oslo"]]]])   // object arguments
        let calls = a.calls(tools: []) + c2.calls(tools: [])
        XCTAssertEqual(calls.map(\.id), ["a", "b", "o"])
        XCTAssertEqual(calls[0].name, "get_weather", "a repeated name is not appended")
        XCTAssertEqual(calls[0].args, [ToolArg(key: "city", value: .string("X"))])
        XCTAssertEqual(calls[1].args, [], "arguments null = none")
        XCTAssertNil(calls[1].invalidArguments)
        XCTAssertEqual(calls[2].arg("city"), .string("Oslo"))
        XCTAssertFalse(OpenAIToolCallAccumulator().calls(tools: []).count > 0)
        // Valid JSON that is not an object is invalid arguments.
        var b = OpenAIToolCallAccumulator()
        b.add([["index": 0, "id": "z", "function": ["name": "t", "arguments": "[1]"]]])
        XCTAssertEqual(b.calls(tools: []).first?.invalidArguments, "[1]")
        XCTAssertEqual(b.calls(tools: []).first?.args, [])
    }

    func testInvalidArgumentsAreNeverWrittenBack() {
        let c = ToolCall(id: "i", name: "t", args: [], invalidArguments: "{broken")
        XCTAssertEqual(OpenAIToolFormat.argumentsJSON(c), "{}")
    }

    func testStrictNumbers() {
        for bad in ["01", "1.", "-", "1e", ".5", "+1", "1e+", "--1", "0x10"] { XCTAssertNil(OpenAIToolFormat.parseJSON(bad), bad) }
        XCTAssertEqual(OpenAIToolFormat.parseJSON("-0.5e+2"), .number(-50))
        XCTAssertEqual(OpenAIToolFormat.parseJSON("0"), .int(0))
        XCTAssertEqual(OpenAIToolFormat.parseJSON("-12"), .int(-12))
        XCTAssertEqual(OpenAIToolFormat.parseJSON("12345678901234567890"), .number(12345678901234567890))
    }

    /// A long call stream (first delta early, the end late) is not "no first content": the router's budget (0.3 s) must
    /// not fail it over, and the call arrives complete.
    func testSlowCallStreamIsNotFailedOverByTheBudget() async throws {
        let s = try LoopbackServer()
        try await s.start()
        defer { s.stop() }
        s.steps = [.send(LoopbackServer.head()),
                   .send(sse(["tool_calls": [tc(0, id: "c1", name: "echo_args", args: #"{"text":"a"#)]])), .wait(0.25),
                   .send(sse(["tool_calls": [tc(0, args: #"b c"#)]])), .wait(0.25),
                   .send(sse(["tool_calls": [tc(0, args: #"d","count":4}"#)]])), .wait(0.25),
                   .send(finish("tool_calls") + done), .close]
        let remote = provider(base: s.base)
        let r = LLMRouter(local: local, makeRemote: { remote }, mode: { .remotePreferredWithLocalFallback }, firstContentBudget: { 0.3 })
        r.hedgeDelay = 0.1
        r.setStatus = { _, _ in }
        r.hooks = RouteHooks(settle: { _ in }, segmentsBegun: { 0 }, peekPrefix: { "" }, commitPrefix: { "" }, audioNearlyDrained: { true })
        var ev: [LLMEvent] = []
        for try await e in r.streamResponse(messages: [ChatMessage(role: .user, content: "x")], params: params(), tools: [Self.echoSpec]) { ev.append(e) }
        XCTAssertEqual(r.fallbackCount, 0)
        XCTAssertEqual(local.fresh, 0)
        XCTAssertEqual(r.lastRoute, "remote")
        XCTAssertTrue(ev.contains(.toolCallStarted))
        let calls = ev.compactMap { e -> [ToolCall]? in if case .toolCalls(let c) = e { return c } else { return nil } }.first
        XCTAssertEqual(calls?.first?.arg("text"), .string("ab cd"))
        XCTAssertEqual(calls?.first?.arg("count"), .int(4))
    }

    /// The stall watchdog also watches a reply that is only tool calls.
    func testStallWatchdogCoversToolOnlyReplies() async throws {
        let s = try LoopbackServer()
        try await s.start()
        defer { s.stop() }
        s.steps = [.send(LoopbackServer.head()), .send(sse(["tool_calls": [tc(0, id: "c1", name: "get_weather", args: #"{"city":""#)]])),
                   .wait(RemoteOpenAIProvider.stallGap + 0.4),
                   .send(sse(["tool_calls": [tc(0, args: #"Rome"}"#)]])), .send(finish("tool_calls") + done), .close]
        let p = provider(base: s.base)
        var stalls: [RemoteStall] = []
        p.onStall = { stalls.append($0) }
        let r = try await steps(p, [ChatMessage(role: .user, content: "x")], tools: [Self.weatherSpec])
        XCTAssertEqual(stalls, [.suspected, .recovered])
        XCTAssertEqual(r.calls.first?.first?.arg("city"), .string("Rome"))
    }

    // MARK: Router: tools on every path

    private var local = FakeLocal()
    private var remote = FakeRemote()
    private var mode = LLMMode.remotePreferredWithLocalFallback
    private var begun = 0

    private func router(budget: TimeInterval = 1) -> LLMRouter {
        let r = LLMRouter(local: local, makeRemote: { [unowned self] in self.remote },
                          mode: { [unowned self] in self.mode }, firstContentBudget: { budget })
        r.hedgeDelay = 0.1
        r.reasoningBudget = 0.5
        r.setStatus = { _, _ in }
        r.hooks = RouteHooks(settle: { _ in }, segmentsBegun: { [unowned self] in self.begun },
                             peekPrefix: { "Hello there. How are " }, commitPrefix: { "Hello there. How are " }, audioNearlyDrained: { true })
        return r
    }

    private var toolHistory: [ChatMessage] {
        Array(history.prefix(4)) + [ChatMessage(role: .user, content: "and Rome?")]
    }
    private func run(_ r: LLMRouter, tools: [ToolSpec]) async throws -> [LLMEvent] {
        var ev: [LLMEvent] = []
        for try await e in r.streamResponse(messages: toolHistory, params: .voiceDefault, tools: tools) { ev.append(e) }
        return ev
    }
    private let offered = [RemoteToolTests.weatherSpec, RemoteToolTests.timeSpec]

    func testLocalOnlyGetsTheTools() async throws {
        mode = .localOnly
        _ = try await run(router(), tools: offered)
        XCTAssertEqual(local.toolsSeen, [offered])
        XCTAssertEqual(local.messagesSeen, [toolHistory])
    }

    func testRemoteOnlyGetsTheToolsAndCallsAreANormalEnd() async throws {
        mode = .remoteOnly
        let call = ToolCall(id: "c1", name: "get_weather", args: [ToolArg(key: "city", value: .string("Rome"))])
        remote.script = [.calls([call]), .end]
        let r = router()
        let ev = try await run(r, tools: offered)
        XCTAssertEqual(remote.toolsSeen, [offered])
        XCTAssertEqual(remote.messagesSeen, [toolHistory])
        XCTAssertTrue(ev.contains(.toolCalls([call])))
        XCTAssertEqual(r.lastRoute, "remote")
        XCTAssertEqual(local.fresh, 0)
    }

    func testRemoteStepWithCallsIsNotAFailureOrAFallback() async throws {
        let call = ToolCall(id: "c1", name: "get_time", args: [ToolArg(key: "city", value: .string("Rome"))])
        remote.script = [.wait(150), .calls([call]), .end]   // no text at all: not "empty", not slow
        let r = router(budget: 1)
        let ev = try await run(r, tools: offered)
        XCTAssertTrue(ev.contains(.toolCalls([call])))
        XCTAssertEqual(r.fallbackCount, 0)
        XCTAssertEqual(r.lastRoute, "remote")
        XCTAssertEqual(local.fresh, 0, "no local reply started")
        XCTAssertEqual(remote.toolsSeen, [offered])
        XCTAssertEqual(local.warmTools, [offered], "the hedge prefill is the same prompt, tools included")
    }

    func testFirstContentFailoverKeepsToolsAndHistory() async throws {
        remote.script = [.hang]
        let r = router(budget: 0.25)
        _ = try await run(r, tools: offered)
        XCTAssertEqual(r.lastFallbackReason, "timeout")
        XCTAssertEqual(local.toolsSeen, [offered])
        XCTAssertEqual(local.messagesSeen.last, toolHistory, "the fallback answers with the tool history intact")
    }

    func testMidReplyRestartAndContinuationKeepTools() async throws {
        remote.script = [.tok("Hello "), .fail(RemoteError.network("reset"))]
        begun = 0
        _ = try await run(router(), tools: offered)
        XCTAssertEqual(local.toolsSeen, [offered], "restart: a fresh local reply with the tools")
        local = FakeLocal(); remote = FakeRemote()
        remote.script = [.tok("Hello there. How are yo"), .fail(RemoteError.truncated)]
        begun = 1
        _ = try await run(router(), tools: offered)
        XCTAssertEqual(local.continuationTools, [offered], "continuation: the same tools")
        XCTAssertEqual(local.messagesSeen.last, toolHistory)
    }

    func testBreakerOpenGoesLocalWithTools() async throws {
        remote.script = [.fail(RemoteError.http(status: 500, detail: "x"))]
        let r = router()
        for _ in 0..<3 { _ = try await run(r, tools: offered) }
        XCTAssertEqual(local.toolsSeen, [offered, offered, offered], "every turn answered locally, with the tools and the history")
        XCTAssertTrue(local.messagesSeen.allSatisfy { $0 == toolHistory })
    }

    // MARK: Live against the Mac server (llama-server --jinja, Volocal v5)

    func testPassAfterTheLastRoundMayNotCall() throws {
        var cfg = RemoteServerConfig(); cfg.baseURL = "http://x:1/v1"; cfg.modelName = "m"; cfg.serverType = .llamaCpp
        let tools = OpenAIToolFormat().templateTools([Self.echoSpec])
        func body(_ allowed: Bool, token: Int? = nil) -> [String: Any] {
            RemoteOpenAIProvider.requestBody(messages: history, params: params(), config: cfg, thinkingOff: true, tools: tools, callsAllowed: allowed, openerToken: token)
        }
        let offered = body(true, token: 9)
        XCTAssertNil(offered["logit_bias"]); XCTAssertNil(offered["tool_choice"])
        let last = body(false, token: 9)
        XCTAssertEqual((last["tools"] as? [[String: Any]])?.count, 1, "the prompt still shows the tools")
        XCTAssertNil(last["tool_choice"], "llama.cpp still writes a call as text under `none`")
        let sent = String(decoding: try XCTUnwrap(RemoteOpenAIProvider.encode(last, tools: tools)), as: UTF8.self)
        XCTAssertTrue(sent.contains(#""logit_bias":[[9,false]]"#), "the opener's token can never be sampled: \(sent.prefix(300))")
        XCTAssertNil(body(false)["logit_bias"], "an opener that is not one token is not banned")
        cfg.serverType = .openAI
        let strict = body(false, token: 9)
        XCTAssertEqual(strict["tool_choice"] as? String, "none"); XCTAssertNil(strict["logit_bias"])
        XCTAssertEqual(RemoteOpenAIProvider.serverRoot(base: "http://x:1"), "http://x:1")
        XCTAssertEqual(RemoteOpenAIProvider.serverRoot(base: "http://x:1/v1/"), "http://x:1")
    }

    private var live: RemoteOpenAIProvider { provider(base: "\(Self.host):8091/v1") }

    /// After the last round the Mac server's model answers in words, however plainly it is asked to call: the request bans the
    /// one token its own tokenizer gives for the call opener.
    func testLiveNoCallAfterTheLastRound() async throws {
        var cfg = RemoteServerConfig(); cfg.baseURL = "\(Self.host):8091/v1"; cfg.modelName = "local"; cfg.serverType = .llamaCpp
        let found = try await RemoteOpenAIProvider.openerToken(config: cfg, timeout: 10)
        let token = try XCTUnwrap(found, "Qwen3.5 opens a call with one token")
        let p = live
        p.promptTools = [Self.lookSpec]
        for ask in ["Use the look tool now.", "Look again, right now.", "Call look and tell me what is in front of you."] {
            let r = try await steps(p, [ChatMessage(role: .user, content: ask)], tools: [], max: 60)
            print("[V06] no round left ask=\(ask.debugDescription) text=\(r.text.debugDescription) calls=\(r.calls.count)")
            XCTAssertTrue(r.calls.isEmpty, "no call: \(r.calls)")
            XCTAssertFalse(r.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "a spoken reply")
            let sent = String(decoding: try XCTUnwrap(p.debugLastRequestBody), as: UTF8.self)
            XCTAssertTrue(sent.contains(#""logit_bias":[[\#(token),false]]"#) && sent.contains(#""name":"look""#), "the ban and the tools are both sent")
        }
    }

    /// Values come back exactly: a string with spaces and punctuation, an int and a multi-line body with brackets; then
    /// the result goes back in history and the model answers in words.
    func testLiveEchoArgsRoundTrip() async throws {
        let code = "def f(a):\n    return [a, {\"k\": (a + 1)}]"
        let ask = "Call echo_args now with text \"hello brave world\", count 7, loud false and this exact body:\n\(code)"
        let r = try await steps(live, [ChatMessage(role: .user, content: ask)], tools: [Self.echoSpec])
        print("[V04c] echo step text=\(r.text.debugDescription) calls=\(r.calls.map { $0.map { "\($0.name) \(OpenAIToolFormat.argumentsJSON($0))" } })")
        let call = try XCTUnwrap(r.calls.first?.first, "the model must call echo_args; it said: \(r.text)")
        XCTAssertEqual(call.name, "echo_args")
        XCTAssertEqual(call.arg("text"), .string("hello brave world"))
        XCTAssertEqual(call.arg("count"), .int(7))
        XCTAssertEqual(call.body, code, "the body arrives exactly, brackets and newlines included")
        // The result goes back as history; the next step is a plain answer.
        let msgs = [ChatMessage(role: .user, content: ask), ChatMessage(role: .assistant, content: "", toolCalls: [call]),
                    ChatMessage(role: .tool, content: "echoed: hello brave world x7", toolCallID: call.id)]
        let after = try await steps(live, msgs, tools: [Self.echoSpec])
        print("[V04c] echo reply=\(after.text.debugDescription) calls=\(after.calls.count)")
        XCTAssertTrue(after.calls.isEmpty, "no second call once the result is in")
        XCTAssertTrue(after.text.lowercased().contains("hello"), after.text)
    }

    func testLiveParallelStepIsOneStepWithTwoCalls() async throws {
        let r = try await steps(live, [ChatMessage(role: .user, content: "Check the weather in Paris and the time in Tokyo.")], tools: [Self.weatherSpec, Self.timeSpec])
        print("[V04c] parallel step events=\(r.calls.count) calls=\(r.calls.map { $0.map { "\($0.name) \(OpenAIToolFormat.argumentsJSON($0))" } })")
        XCTAssertEqual(r.calls.count, 1, "one step")
        let calls = try XCTUnwrap(r.calls.first)
        XCTAssertEqual(calls.count, 2)
        let w = try XCTUnwrap(calls.first { $0.name == "get_weather" }), t = try XCTUnwrap(calls.first { $0.name == "get_time" })
        XCTAssertEqual(w.arg("city"), .string("Paris"))
        XCTAssertEqual(t.arg("city"), .string("Tokyo"))
        XCTAssertEqual(Set(calls.map(\.id)).count, 2, "distinct call ids")
        // Both results back in one go: the model answers with both.
        let msgs: [ChatMessage] = [ChatMessage(role: .user, content: "Check the weather in Paris and the time in Tokyo."),
                                   ChatMessage(role: .assistant, content: "", toolCalls: calls)] + calls.map {
            ChatMessage(role: .tool, content: $0.name == "get_weather" ? "Paris: 14 C and cloudy" : "Tokyo: 21:30", toolCallID: $0.id)
        }
        let after = try await steps(live, msgs, tools: [Self.weatherSpec, Self.timeSpec])
        print("[V04c] parallel reply=\(after.text.debugDescription)")
        XCTAssertTrue(after.calls.isEmpty, "no further call once both results are in")
        XCTAssertFalse(after.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "the model answers after both results")
    }

    private struct Phrase: Decodable { var text: String; var expect: String }
    private struct Phrases: Decodable { var core: [Phrase]; var calibration: [Phrase]; var heldout: [Phrase] }

    private func decide(_ set: [Phrase], name: String) async throws -> (correct: Int, falseLooks: Int, missed: [String]) {
        var correct = 0, falseLooks = 0
        var missed: [String] = []
        // The system text the app sends: the default persona and the mood instruction (the provider adds the look lead).
        let system = PromptComposer.compose().full
        for ph in set {
            let r = try await steps(provider(base: "\(Self.host):8091/v1", system: system), [ChatMessage(role: .user, content: ph.text)], tools: [Self.lookSpec], max: 60)
            let looked = r.calls.flatMap { $0 }.contains { $0.name == "look" }
            let ok = looked == (ph.expect == "look")
            if ok { correct += 1 } else { missed.append(ph.text) }
            if looked && ph.expect != "look" { falseLooks += 1 }
            print("[V04c] \(name) \(ok ? "ok  " : "MISS") expect=\(ph.expect) got=\(looked ? "look" : "none") \"\(ph.text)\"")
        }
        print("[V04c] \(name) correct=\(correct)/\(set.count) false_looks=\(falseLooks)")
        return (correct, falseLooks, missed)
    }

    private func phrases() throws -> Phrases {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "tool-phrases", withExtension: "json"))
        return try JSONDecoder().decode(Phrases.self, from: Data(contentsOf: url))
    }

    func testLiveLookCoreSet() async throws {
        let set = try phrases().core
        XCTAssertEqual(set.count, 12)
        let r = try await decide(set, name: "core")
        XCTAssertEqual(r.correct, 12, "core must be 12/12; missed: \(r.missed)")
    }

    func testLiveLookHeldOutSet() async throws {
        let set = try phrases().heldout
        XCTAssertGreaterThanOrEqual(set.count, 30)
        let r = try await decide(set, name: "heldout")
        XCTAssertGreaterThanOrEqual(Double(r.correct) / Double(set.count), 0.9, "held-out accuracy; missed: \(r.missed)")
        XCTAssertLessThanOrEqual(r.falseLooks, 1, "false looks; missed: \(r.missed)")
    }
}
