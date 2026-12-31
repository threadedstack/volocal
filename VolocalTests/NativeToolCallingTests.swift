import XCTest
@testable import Volocal

/// V04d: the pieces of native tool calling that need no model weights: the first-position opener check, the call parser over a
/// streamed reply, and llama.cpp's own lazy grammar (against a real vocabulary) for the grammar each format hands it.
// target: sim (pure logic: no model weights, no audio, no timing)
final class NativeToolCallingTests: XCTestCase {
    private static let look = ToolSpec(name: "look", description: "Look.", schema: .none, final: true)
    private static let echo = ToolSpec(name: "echo_args", description: "Echo.", schema: ToolSchema(fields: [
        ToolField(name: "text", kind: .string), ToolField(name: "count", kind: .int)]))
    private static let tools = [look, echo]

    private func format(_ id: String) throws -> any ToolFormat {
        try XCTUnwrap(ToolFormatResolver.format(id: id, templateText: nil, conversationStart: Date()))
    }

    // MARK: First position

    func testOpenerCheck() throws {
        XCTAssertTrue(NativeToolCalling.startsCall("<tool_call>", opener: try format("qwen35").callOpener))
        XCTAssertTrue(NativeToolCalling.startsCall("<|tool_call_start|>", opener: try format("lfm2").callOpener))
        // Multi-token openers: the opener's first token.
        XCTAssertTrue(NativeToolCalling.startsCall("{\"", opener: try format("llama3").callOpener))
        XCTAssertTrue(NativeToolCalling.startsCall("```", opener: try format("gemma3").callOpener))
        // Anything else is the reply: the mood tag is written for the model.
        for piece in ["[", "Hello", " I", "<think>", "", "  "] {
            XCTAssertFalse(NativeToolCalling.startsCall(piece, opener: try format("qwen35").callOpener), piece)
        }
        XCTAssertFalse(NativeToolCalling.startsCall("Sure", opener: try format("llama3").callOpener))
    }

    func testTheCallIsTheOpenersProbabilityAgainstTheThreshold() throws {
        let qwen = try format("qwen35").callOpener, stub = "[mood:"
        let th = NativeToolCalling.calibratedThreshold
        XCTAssertTrue(NativeToolCalling.isCall(p: th, piece: "[m", opener: qwen, stub: stub), "at the threshold: a call, whatever the top token is")
        XCTAssertTrue(NativeToolCalling.isCall(p: min(th + 0.01, 1), piece: "[m", opener: qwen, stub: stub), "above it: a call")
        XCTAssertFalse(NativeToolCalling.isCall(p: th - 0.01, piece: "<tool_call>", opener: qwen, stub: stub), "below it: no call even when the opener is the top token")
        XCTAssertFalse(NativeToolCalling.isCall(p: 0, piece: "[m", opener: qwen, stub: stub))
        // No probability (not read): the top token decides.
        XCTAssertTrue(NativeToolCalling.isCall(p: nil, piece: "<tool_call>", opener: qwen, stub: stub))
        XCTAssertFalse(NativeToolCalling.isCall(p: nil, piece: "[m", opener: qwen, stub: stub))
        // A format whose opener shares its start with the mood tag never uses the probability.
        let compact = try format("compact").callOpener
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.99, piece: "Hello", opener: compact, stub: stub))
        XCTAssertTrue(NativeToolCalling.isCall(p: 0.0, piece: "[", opener: compact, stub: stub))
    }

    func testCompactOpenerSharesItsFirstCharacterWithTheMoodTag() throws {
        let compact = try format("compact")
        XCTAssertEqual(NativeToolCalling.sharedHead(compact.callOpener, "[mood:"), "[")
        XCTAssertEqual(NativeToolCalling.sharedHead(try format("qwen35").callOpener, "[mood:"), "")
    }

    func testControlMarkersAndTriggers() throws {
        XCTAssertEqual(NativeToolCalling.specialTexts(try format("lfm2")), ["<|tool_call_start|>", "<|tool_call_end|>"])
        XCTAssertEqual(NativeToolCalling.specialTexts(try format("qwen35")), ["<tool_call>", "</parameter>", "</function>", "</tool_call>"])
        XCTAssertEqual(NativeToolCalling.specialTexts(try format("llama3")), [], "no tags in Llama's bare JSON call")
        XCTAssertEqual(NativeToolCalling.trigger(try format("qwen35")), "<tool_call>")
        XCTAssertEqual(NativeToolCalling.trigger(try format("llama3")), "{\"name\":")
        for id in ["qwen35", "hermes", "llama3", "lfm2", "gemma3", "compact"] {
            let spec = try XCTUnwrap(NativeToolCalling.grammarSpec(format: try format(id), tools: Self.tools), id)
            XCTAssertTrue(spec.grammar.hasPrefix("root ::="), id)
            XCTAssertEqual(NativeToolCalling.grammarSpec(format: try format(id), tools: Self.tools), spec, "cached, equal")
        }
        XCTAssertNil(NativeToolCalling.grammarSpec(format: try format("qwen35"), tools: []))
    }

    // MARK: The parser over a streamed reply

    private func run(_ id: String, _ text: String, step: Int = 1) throws -> (text: String, pass: NativeToolPass) {
        var pass = NativeToolPass(format: try format(id), tools: Self.tools, thinking: .off)
        var out = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count { out += pass.feed(String(chars[i..<min(i + step, chars.count)])); i += step }
        out += pass.finish()
        return (out, pass)
    }

    func testTextBeforeACallIsPassedOnAndTheCallTextIsKeptVerbatim() throws {
        let call = "<tool_call>\n<function=look>\n</function>\n</tool_call>"
        for step in [1, 3, 1000] {
            let r = try run("qwen35", "[mood:curious:2] Let me look. \n" + call, step: step)
            XCTAssertEqual(r.text, "[mood:curious:2] Let me look.", "step \(step)")
            XCTAssertEqual(r.pass.calls.map(\.name), ["look"])
            // Whatever the model wrote between its words and the call is part of the history (recurrent state cannot be rolled back).
            XCTAssertEqual(r.pass.rawCallText, " \n" + call, "step \(step)")
        }
    }

    func testParallelCallsAreTheModelsOwnAndTextAfterThemIsNotSpoken() throws {
        let a = "<tool_call>\n<function=look>\n</function>\n</tool_call>"
        let b = "<tool_call>\n<function=echo_args>\n<parameter=text>\nhi there\n</parameter>\n<parameter=count>\n3\n</parameter>\n</function>\n</tool_call>"
        let r = try run("qwen35", a + "\n" + b + "\nDone.", step: 2)
        XCTAssertEqual(r.pass.calls.map(\.name), ["look", "echo_args"])
        XCTAssertEqual(r.pass.calls[1].arg("text"), .string("hi there"))
        XCTAssertEqual(r.pass.calls[1].arg("count"), .int(3))
        XCTAssertEqual(r.text, "", "the reply after the calls continues in the next pass")
        XCTAssertEqual(r.pass.rawCallText, a + "\n" + b)
        XCTAssertGreaterThan(r.pass.droppedAfterCall, 0)
    }

    func testAReplyWithoutACallPassesThroughAndAnUnfinishedCallIsNeverSpoken() throws {
        let plain = try run("qwen35", "[mood:happy] Hello <there> friend.", step: 1)
        XCTAssertEqual(plain.text, "[mood:happy] Hello <there> friend.")
        XCTAssertTrue(plain.pass.calls.isEmpty)
        XCTAssertNil(plain.pass.rawCallText)
        let cut = try run("qwen35", "Okay. <tool_call>\n<function=lo", step: 1)
        XCTAssertEqual(cut.text, "Okay.")
        XCTAssertTrue(cut.pass.calls.isEmpty)
        XCTAssertNil(cut.pass.rawCallText)
    }

    func testEveryFamilyReadsItsOwnCallSyntax() throws {
        let cases: [(String, String)] = [
            ("hermes", "<tool_call>\n{\"name\": \"look\", \"arguments\": {}}\n</tool_call>"),
            ("llama3", "{\"name\": \"look\", \"parameters\": {}}"),
            ("lfm2", "<|tool_call_start|>[look()]<|tool_call_end|>"),
            ("gemma3", "```tool_code\nlook()\n```"),
            ("compact", "[call:look]"),
        ]
        for (id, text) in cases {
            let r = try run(id, "Sure. " + text, step: 1)
            XCTAssertEqual(r.pass.calls.map(\.name), ["look"], id)
            XCTAssertEqual(r.pass.rawCallText?.trimmingCharacters(in: .whitespaces), text, id)
        }
    }

    // MARK: llama.cpp's lazy grammar

    private static var probeCheck: GrammarCheck?
    private func probe() throws -> GrammarCheck {
        if let p = Self.probeCheck { return p }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "tool-vocab-qwen2", withExtension: "gguf"))
        let p = try XCTUnwrap(GrammarCheck(vocabPath: url.path))
        Self.probeCheck = p
        return p
    }

    func testLazyGrammarLeavesProseFreeAndConstrainsTheCallAfterItsOpener() throws {
        let spec = try XCTUnwrap(NativeToolCalling.grammarSpec(format: try format("qwen35"), tools: Self.tools))
        let check = try probe()
        let prose = try XCTUnwrap(check.runLazy(spec, pieces: ["Sure, one moment. "]))
        XCTAssertFalse(prose.constrained, "ordinary text is not constrained")
        let opened = try XCTUnwrap(check.runLazy(spec, pieces: ["Sure. ", "<tool_call>\n<function="]))
        XCTAssertTrue(opened.constrained, "after the opener only valid call syntax is allowed")
        XCTAssertFalse(opened.endAllowed)
        let done = try XCTUnwrap(check.runLazy(spec, pieces: ["<tool_call>\n<function=look>\n</function>\n</tool_call>"]))
        XCTAssertTrue(done.constrained)
        XCTAssertTrue(done.endAllowed, "a finished call ends the pass")
    }

    func testLazyGrammarRejectsWrongToolsAndMissingArguments() throws {
        let spec = try XCTUnwrap(NativeToolCalling.grammarSpec(format: try format("qwen35"), tools: Self.tools))
        let check = try probe()
        // GrammarCheck.run starts at the root (the call, opener included): the lazy part is covered above.
        XCTAssertTrue(try XCTUnwrap(check.run(spec.grammar, "<tool_call>\n<function=look>\n</function>\n</tool_call>")).accepted)
        XCTAssertFalse(try XCTUnwrap(check.run(spec.grammar, "<tool_call>\n<function=weather>\n</function>\n</tool_call>")).accepted)
        XCTAssertFalse(try XCTUnwrap(check.run(spec.grammar, "<tool_call>\n<function=echo_args>\n</function>\n</tool_call>")).complete)
    }

    func testAMultiTokenTriggerStartsTheGrammarOnlyWhereTheTextEndsExactlyWithIt() throws {
        let spec = try XCTUnwrap(NativeToolCalling.grammarSpec(format: try format("llama3"), tools: Self.tools))
        let check = try probe()
        let none = try XCTUnwrap(check.runLazy(spec, pieces: ["Sure {", "\"x\": 1}"]))
        XCTAssertFalse(none.constrained)
        let hit = try XCTUnwrap(check.runLazy(spec, pieces: ["Sure ", "{\"", "name", "\":"]))
        XCTAssertTrue(hit.constrained, "the call grammar starts once the text ends with {\"name\":")
        XCTAssertNil(hit.triggerToken)
    }

    // MARK: The prompt of a whole look turn

    /// The final pass after `look`: Qwen3.5's own template renders the tools block, the user turn, the call step (the call once, as the model
    /// wrote it), the tool response with the picture marker and the reply prefix. Byte for byte.
    func testTheFinalPassOfALookTurnIsTheTrainedFormatWithTheCallOnce() throws {
        let texts = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "tool-golden-templates", withExtension: "json"))
        let tree = try XCTUnwrap(ToolJSON.parse(String(contentsOf: texts, encoding: .utf8)))
        guard case .object(let fams) = tree, case .object(let q)? = fams.first(where: { $0.key == "qwen35" })?.value,
              case .string(let templateText)? = q.first(where: { $0.key == "chatTemplate" })?.value else { return XCTFail("no qwen35 template") }
        let src = GGUFSource(engine: .jinja, text: templateText, bosToken: "", eosToken: "<|im_end|>", thinkKwarg: "enable_thinking")
        let tpl = ChatTemplate(id: "gguf", displayName: "qwen35", style: .gguf, bos: "", eos: "<|im_end|>", stopWords: [], defaultSystemPrompt: "",
                               thinkingPolicy: .none, gguf: src)
        let format = try XCTUnwrap(ToolFormatResolver.format(id: "qwen35", templateText: templateText, conversationStart: Date()))
        let call = "<tool_call>\n<function=look>\n</function>\n</tool_call>"
        let img = VisionImage(width: 2, height: 2, rgb: Data(repeating: 9, count: 12))
        // The turns as the provider assembles them: the fitter's body of the call step holds the call markup (sizing only).
        let source = [ChatMessage(role: .user, content: "What am I holding?"),
                      ChatMessage(role: .assistant, content: "", toolCalls: [ToolCall(id: "c1", name: "look")], toolCallText: call),
                      ChatMessage(role: .tool, content: LookToolText.resultNote, images: [img], toolCallID: "c1")]
        let fittedBodies = ["What am I holding?", ChatTemplates.sanitize("") + call, LookToolText.resultNote]
        var messages = [ChatMessage(role: .system, content: "You are a test persona.")]
        for (m, b) in zip(source, fittedBodies) { messages.append(LocalLlamaProvider.fittedMessage(m, body: b, keepImages: true)) }
        let spec = LookTool().spec.forLocal
        let out = tpl.render(messages + [ChatMessage(role: .assistant, content: "[mood:")], addGenerationPrompt: true, thinking: .off,
                             continueFinalAssistant: true, tooling: ToolPrompt(format: format, tools: [spec]))
        XCTAssertFalse(out.contains("\u{200D}"), "no neutralised markup in the prompt")
        XCTAssertEqual(out.components(separatedBy: "<function=look>").count - 1, 1, "the call is written once")
        XCTAssertEqual(out.components(separatedBy: "<tools>").count - 1, 1, "the tools block is in the final pass")
        XCTAssertFalse(out.contains("[mood:neutral"), "no made-up mood in front of the call")
        let tools = "<|im_start|>system\n# Tools\n\nYou have access to the following functions:\n\n<tools>\n"
            + ToolFormats.toolsJSON([spec]).joined(separator: "\n") + "\n</tools>"
        XCTAssertTrue(out.hasPrefix(tools))
        let tail = try XCTUnwrap(out.components(separatedBy: "</IMPORTANT>\n\n").last)
        XCTAssertEqual(tail.components(separatedBy: "<tool_call>").count - 1, 1, "exactly one tool_call block after the tools section")
        XCTAssertEqual(tail, "You are a test persona.<|im_end|>\n<|im_start|>user\nWhat am I holding?<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
                       + call + "<|im_end|>\n<|im_start|>user\n<tool_response>\n" + MediaMarker.prefix(forImages: 1) + LookToolText.resultNote
                       + "\n</tool_response><|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n[mood:")
    }
}
