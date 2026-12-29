import XCTest
@testable import Volocal

// target: sim
/// `calculate` (issue 1): the 39 rows of the training agent's table, the never-crash rules, and the definition as every path sends it.
final class CalculateToolTests: XCTestCase {
    /// Expression -> the line the tool returns (the training agent's test table, issue 1).
    static let table: [(String, String)] = [
        (#"7 * 8"#, #"{"result": "56"}"#),
        (#"2 + 3 * 4"#, #"{"result": "14"}"#),
        (#"(2 + 3) * 4"#, #"{"result": "20"}"#),
        (#"10 - 3 - 2"#, #"{"result": "5"}"#),
        (#"2^3^2"#, #"{"result": "512"}"#),
        (#"-2^2"#, #"{"result": "-4"}"#),
        (#"15% * 84"#, #"{"result": "12.6"}"#),
        (#"84 * (1 + 15%)"#, #"{"result": "96.6"}"#),
        (#"42 / 60 * 100"#, #"{"result": "70"}"#),
        (#"1,250 + 50"#, #"{"result": "1,300"}"#),
        (#"1250 * 2"#, #"{"result": "2,500"}"#),
        (#"100 / 3"#, #"{"result": "about 33.33"}"#),
        (#"2 / 3"#, #"{"result": "about 0.67"}"#),
        (#"1 / 400"#, #"{"result": "0.0025"}"#),
        (#"0.1 + 0.2"#, #"{"result": "0.3"}"#),
        (#"33 / 2"#, #"{"result": "16.5"}"#),
        (#"0.125 * 1"#, #"{"result": "about 0.13"}"#),
        (#"sqrt(81)"#, #"{"result": "9"}"#),
        (#"sqrt(2)"#, #"{"result": "about 1.41"}"#),
        (#"4:40 PM - 9:15 AM"#, #"{"result": "7 hours 25 minutes"}"#),
        (#"6:30 AM - 11:00 PM"#, #"{"result": "7 hours 30 minutes"}"#),
        (#"16:40 - 9:15"#, #"{"result": "7 hours 25 minutes"}"#),
        (#"7:00 PM + 2 * 60"#, #"{"result": "9:00 PM"}"#),
        (#"2:30 PM - 45"#, #"{"result": "1:45 PM"}"#),
        (#"11:30 PM + 45"#, #"{"result": "12:15 AM"}"#),
        (#"10:15 AM - 10:15 AM"#, #"{"result": "0 minutes"}"#),
        (#"(5:00 PM - 9:00 AM) - 30"#, #"{"result": "7 hours 30 minutes"}"#),
        (#"(5:00 PM - 9:00 AM) * 5"#, #"{"error": "could not read the expression"}"#),
        (#"5 / 0"#, #"{"error": "cannot divide by zero"}"#),
        (#"sqrt(-4)"#, #"{"error": "no real answer"}"#),
        (#"9^99"#, #"{"error": "number too large"}"#),
        (#"2 +"#, #"{"error": "could not read the expression"}"#),
        (#"two plus two"#, #"{"error": "could not read the expression"}"#),
        (#"5:10 PM - 3 hours"#, #"{"result": "2:10 PM"}"#),
        (#"9:30 AM + 1.5 hours"#, #"{"result": "11:00 AM"}"#),
        (#"2:30 PM - 45 minutes"#, #"{"result": "1:45 PM"}"#),
        (#"7:00 PM + 1 hour + 30 minutes"#, #"{"result": "8:30 PM"}"#),
        (#"3 hours * 2"#, #"{"error": "could not read the expression"}"#),
        (#"5:10 PM - 3 days"#, #"{"error": "could not read the expression"}"#)
    ]

    static let literal = #"{"type": "function", "function": {"name": "calculate", "description": "Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM.", "parameters": {"type": "object", "properties": {"expression": {"type": "string"}}, "required": ["expression"]}}}"#
    static let compact = #"{"type":"function","function":{"name":"calculate","description":"Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM.","parameters":{"type":"object","properties":{"expression":{"type":"string"}},"required":["expression"]}}}"#

    func call(_ e: String) -> ToolCall { ToolCall(name: "calculate", args: [ToolArg(key: "expression", value: .string(e))]) }

    func testAllThirtyNineRowsOfTheTable() async {
        XCTAssertEqual(Self.table.count, 39)
        let tool = CalculateTool()
        for (expression, line) in Self.table {
            let r = await tool.run(call(expression), context: ToolContext())
            XCTAssertEqual(r.text, line, expression)
            XCTAssertEqual(r.kind, line.hasPrefix("{\"error\"") ? .error : .ok, expression)
            XCTAssertEqual(Calculator.line(expression), line, expression)
        }
    }

    func testFlags() async {
        let t = CalculateTool()
        XCTAssertEqual(t.name, "calculate")
        XCTAssertFalse(t.final)
        XCTAssertFalse(t.needsNetwork)
        XCTAssertFalse(t.sideEffects)
        XCTAssertNil(t.timeout)
        XCTAssertEqual(t.maxResultChars, Int.max)
        let on = await t.enabled
        XCTAssertTrue(on)
    }

    func testACallWithoutAStringExpressionIsAnError() async {
        let bad = #"{"error": "could not read the expression"}"#
        let tool = CalculateTool()
        var r = await tool.run(ToolCall(name: "calculate"), context: ToolContext())
        XCTAssertEqual(r.text, bad); XCTAssertEqual(r.kind, .error)
        r = await tool.run(ToolCall(name: "calculate", args: [ToolArg(key: "expression", value: .int(56))]), context: ToolContext())
        XCTAssertEqual(r.text, bad)
    }

    /// What the reference does that the table does not show (each checked against the reference's own output).
    func testMoreOfTheReferencesReading() {
        let rows: [(String, String)] = [
            ("5:00 PM - (2:00 PM - 1:00 PM)", #"{"result": "4:00 PM"}"#),
            ("(2:00 PM - 1:00 PM) + 5:00 PM", #"{"result": "6:00 PM"}"#),
            ("2 + 3 * 4 \u{00D7} 2", #"{"result": "26"}"#),
            ("8 \u{00F7} 2 \u{2212} 1 \u{2013} 1", #"{"result": "2"}"#),
            ("1,2345 + 1", #"{"error": "could not read the expression"}"#),
            ("0^0", #"{"result": "1"}"#),
            ("0^-1", #"{"error": "cannot divide by zero"}"#),
            ("(-8)^0.5", #"{"error": "no real answer"}"#),
            ("2^0.5", #"{"result": "about 1.41"}"#),
            ("2^-2", #"{"result": "0.25"}"#),
            ("10^15", #"{"error": "number too large"}"#),
            ("0.00001234", #"{"result": "about 0.000012"}"#),
            ("12:60", #"{"error": "could not read the expression"}"#),
            ("13:00 PM", #"{"error": "could not read the expression"}"#),
            ("12:00 AM", #"{"result": "12:00 AM"}"#),
            ("12:00 PM", #"{"result": "12:00 PM"}"#),
            ("1 hour", #"{"error": "could not read the expression"}"#),
            ("9:30 AM + 90 MINUTES", #"{"result": "11:00 AM"}"#),
            ("(4:00 PM - 2:00 PM) + 10000000000000000000000", #"{"result": "166666666666666666668 hours 40 minutes"}"#),
            ("9:00 AM + 3 hour\u{017F}", #"{"result": "12:00 PM"}"#),
        ]
        for (e, line) in rows { XCTAssertEqual(Calculator.line(e), line, e) }
    }

    func testTextThatIsNoSumIsAnErrorAndNeverCrashes() {
        var rng = SystemRandomNumberGenerator()
        let errors = ["could not read the expression", "cannot divide by zero", "no real answer", "number too large"].map { "{\"error\": \"" + $0 + "\"}" }
        for e in ["", "   ", "\n\t", String(repeating: "x", count: 100_000), String(repeating: "(", count: 100_000), String(repeating: "-", count: 100_000),
                  String(repeating: "2^", count: 50_000) + "2", String(repeating: "(1+", count: 400) + "1" + String(repeating: ")", count: 400)] {
            let l = Calculator.line(e)
            XCTAssertTrue(l.hasPrefix("{\"result\": \"") || errors.contains(l), String(l.prefix(80)))
        }
        // random text with no digit in it is never a sum
        let letters = Array("abcdefghijklmnopqrstuvwxyz +-*/^%()sqrt,.:\u{00E9}\u{4E2D}\u{1F600}")
        for _ in 0..<2000 {
            let s = String((0..<Int.random(in: 1...40, using: &rng)).map { _ in letters.randomElement(using: &rng)! })
            XCTAssertTrue(errors.contains(Calculator.line(s)), s)
        }
    }

    func testBigAndDeepInputsFinishWithOneLine() {
        let inputs = [String(repeating: "9", count: 5000), String(repeating: "(", count: 499) + "1" + String(repeating: ")", count: 499),
                      "1.0001^1000 * 1.0001^1000 * 1.0001^1000", 
                      String(repeating: "12345678901234567890*", count: 1000) + "1", "7^15 / 7^13", "(2^40 + 1) - 2^40", "12345^3 / 12345^2"]
        let want = ["{\"error\": \"number too large\"}", #"{"result": "1"}"#, nil, nil, #"{"result": "49"}"#, #"{"result": "1"}"#, #"{"result": "12,345"}"#]
        for (e, w) in zip(inputs, want) {
            let l = Calculator.line(e)
            XCTAssertTrue(l.hasPrefix("{\"result\": ") || l.hasPrefix("{\"error\": "), String(l.prefix(80)))
            if let w { XCTAssertEqual(l, w) }
        }
    }

    // MARK: the definition, on every path

    func testRenderedDefinitionIsTheLiteral() {
        XCTAssertEqual(ToolJSON.dumps(CalculateTool().spec.forLocal.openAIFunction), Self.literal)
    }

    func testQwen35SystemBlockWritesTheLiteral() {
        let block = Qwen35ToolFormat().systemBlock([CalculateTool().spec.forLocal])
        XCTAssertTrue(block.contains("<tools>\n" + Self.literal + "\n</tools>"), block)
    }

    func testTheQwen35TemplateWritesTheLiteralWithTojson() throws {
        let texts = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "tool-golden-templates", withExtension: "json"))
        let tree = try XCTUnwrap(ToolJSON.parse(String(contentsOf: texts, encoding: .utf8)))
        guard case .object(let fams) = tree, case .object(let q)? = fams.first(where: { $0.key == "qwen35" })?.value,
              case .string(let templateText)? = q.first(where: { $0.key == "chatTemplate" })?.value else { return XCTFail("no qwen35 template") }
        let src = GGUFSource(engine: .jinja, text: templateText, bosToken: "", eosToken: "<|im_end|>", thinkKwarg: "enable_thinking")
        let tpl = ChatTemplate(id: "gguf", displayName: "qwen35", style: .gguf, bos: "", eos: "<|im_end|>", stopWords: [], defaultSystemPrompt: "",
                               thinkingPolicy: .none, gguf: src)
        let format = try XCTUnwrap(ToolFormatResolver.format(id: "qwen35", templateText: templateText, conversationStart: Date()))
        let out = tpl.render([ChatMessage(role: .system, content: "persona"), ChatMessage(role: .user, content: "What's seven times eight?")], addGenerationPrompt: true,
                             thinking: .off, tooling: ToolPrompt(format: format, tools: [CalculateTool().spec.forLocal]))
        XCTAssertTrue(out.contains("<tools>\n" + Self.literal + "\n</tools>"), out)
    }

    func testTheRemoteRequestSendsTheSameDefinition() throws {
        let fn = CalculateTool().spec.forLocal.openAIFunction
        XCTAssertEqual(OpenAIToolFormat.json(fn), Self.compact)
        let sent = RemoteOpenAIProvider.encode(["model": "m"], tools: [fn]).flatMap { String(data: $0, encoding: .utf8) }
        XCTAssertTrue(sent?.contains(#""tools":["# + Self.compact + "]") == true, sent ?? "")
    }

    // MARK: the offer

    @MainActor func testTheToolSectionWithTheThreeAlwaysOnToolsIsPinned() throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "calculate-tool-section", withExtension: "txt"), "calculate-tool-section.txt is missing from the test bundle")
        let golden = try String(contentsOf: file, encoding: .utf8)
        let p = VoicePipeline()
        XCTAssertEqual(Qwen35ToolFormat().systemBlock([p.memoryTool.spec, p.knowledgeTool.spec, p.calculateTool.spec]), golden)
        // the knowledge file with the one definition line added after the knowledge_search line
        let known = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "knowledge-tool-section", withExtension: "txt"))
        var lines = try String(contentsOf: known, encoding: .utf8).components(separatedBy: "\n")
        let at = try XCTUnwrap(lines.firstIndex { $0.contains("\"name\": \"knowledge_search\"") })
        lines.insert(Self.literal, at: at + 1)
        XCTAssertEqual(golden, lines.joined(separator: "\n"))
    }

    @MainActor func testTheOfferedToolsIncludeCalculateAfterKnowledgeSearch() {
        let p = VoicePipeline()
        p.lookAvailable = { false }
        XCTAssertEqual(p.toolRegistry.enabledSpecs().map(\.name), ["search_memory", "knowledge_search", "calculate"])
        p.lookAvailable = { true }
        XCTAssertEqual(p.toolRegistry.enabledSpecs().map(\.name), ["look", "search_memory", "knowledge_search", "calculate"])
    }
}
