import XCTest
@testable import Volocal

/// C03 part 1 changes no prompt; part 2 changes only how much history the window holds. `prompts` runs the steps of `LocalLlamaProvider.run` that decide what a local prompt contains
/// (the history window, the fitter at the loaded context, the template) through `LocalLlamaProvider.assemble`, with a
/// deterministic injected tokenizer, and builds the remote request body; both are compared with `Resources/prompt-golden.json`.
/// The golden was produced by running this same body at commit 4dfb9eef (see `prompt-golden.source.txt`); it is never written by the test.
// target: sim (no model, audio, thermal, lock or performance dependency)
@MainActor
final class PromptUnchangedTests: XCTestCase {
    /// The injected tokenizer: about four bytes per token, deterministic.
    static func count(_ s: String) -> Int { (s.utf8.count + 3) / 4 }

    // BEGIN-COUNTING (the only lines that differ between the lane and 4dfb9eef: there the counts are `count` over each message)
    static func counts(_ messages: [ChatMessage], imageTokens: (ChatMessage) -> Int) async -> [Int] {
        await ContextBudget.messageTokens(messages, tokenizer: "injected", imageTokens: imageTokens, count: { count($0) })
    }
    // END-COUNTING

    private static func words(_ n: Int, _ tag: String) -> String { (0..<n).map { "\(tag)\($0)" }.joined(separator: " ") }

    private static func exchanges(_ n: Int, words per: Int) -> [ChatMessage] {
        (0..<n).flatMap { i in
            [ChatMessage(role: .user, content: "q\(i) " + words(per, "u\(i)_")), ChatMessage(role: .assistant, content: "[mood:happy:2] a\(i) " + words(per, "a\(i)_"))]
        }
    }

    private static var look: ToolSpec { LookTool().spec.forLocal }

    struct Case {
        var name: String
        var template: ChatTemplate
        var nCtx: Int
        var messages: [ChatMessage]
        var tools: [ToolSpec]
    }

    static var cases: [Case] {
        let short = exchanges(2, words: 12) + [ChatMessage(role: .user, content: "hello again")]
        let full = exchanges(40, words: 45) + [ChatMessage(role: .user, content: "the newest question")]
        let call = ToolCall(id: "call_1", name: "look")
        let step: [ChatMessage] = exchanges(3, words: 20) + [
            ChatMessage(role: .user, content: "what is in front of you"),
            ChatMessage(role: .assistant, content: "", toolCalls: [call]),
            ChatMessage(role: .tool, content: LookToolText.resultNote, toolCallID: "call_1"),
            ChatMessage(role: .assistant, content: "[mood:curious:2] A desk with a lamp."),
            ChatMessage(role: .user, content: "thanks")]
        var out: [Case] = []
        for (tn, t) in [("qwen3", ChatTemplates.qwen3), ("gemma", ChatTemplates.gemma), ("llama3", ChatTemplates.llama3)] {
            out.append(Case(name: "short-\(tn)-36864", template: t, nCtx: 36_864, messages: short, tools: []))
            out.append(Case(name: "full-\(tn)-36864", template: t, nCtx: 36_864, messages: full, tools: []))      // the history window cuts
            out.append(Case(name: "full-\(tn)-1024", template: t, nCtx: 1_024, messages: full, tools: []))        // a small override size
            out.append(Case(name: "tool-\(tn)-36864", template: t, nCtx: 36_864, messages: step, tools: [look]))
            out.append(Case(name: "tool-\(tn)-1024", template: t, nCtx: 1_024, messages: step, tools: [look]))
        }
        return out
    }

    static func format(for t: ChatTemplate) -> any ToolFormat { t.id == ChatTemplates.llama3.id ? Llama3ToolFormat() : HermesToolFormat() }

    /// The local prompts and remote request bodies of the set, by name. `prepare` lets a test change the messages first (a cached count).
    static func prompts(prepare: (ChatMessage) -> ChatMessage = { $0 }) async -> [String: String] {
        var out: [String: String] = [:]
        let composed = PromptComposer.compose()
        let params = SamplingParams.voiceDefault
        for c in cases {
            let conversation = c.messages.map(prepare)
            let tooling = c.tools.isEmpty ? nil : ToolPrompt(format: format(for: c.template), tools: c.tools)
            let counts = await Self.counts(conversation, imageTokens: { _ in 0 })
            // The budget terms as the provider measures them (context plan 4.1): the tool block as the template renders it, the room H.
            let system = composed.persona + PromptComposer.suffix(composed.suffix, tools: c.tools)
            let withTools = c.template.render([ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: "")], addGenerationPrompt: true, thinking: .off, tooling: tooling)
            let withoutTools = c.template.render([ChatMessage(role: .system, content: system), ChatMessage(role: .user, content: "")], addGenerationPrompt: true, thinking: .off, tooling: nil)
            let toolTokens = c.tools.isEmpty ? 0 : max(0, count(withTools) - count(withoutTools))
            let reply = ContextBudget.replyReserve(params, thinking: .off)
            let room = max(0, c.nCtx - count(system) - toolTokens - reply)
            var windowStart = -1
            let built = await LocalLlamaProvider.assemble(
                conversation: conversation, counts: counts, hint: 0, room: room, persona: composed.persona,
                protectedSuffix: composed.suffix, renderTools: c.tools, tooling: tooling, template: c.template, thinking: .off,
                onWindow: { start, _ in windowStart = start }, reserve: { reply + toolTokens }, imageTokens: { _ in 0 },
                fit: { input, reserve in PromptFitter.fit(input, budget: max(8, c.nCtx - reserve), count: { count($0) }) },
                limit: c.nCtx - reply, promptTokens: { count($0) })
            let stubbed = c.tools.isEmpty ? LocalLlamaProvider.stubbedPrompt(rendered: built.rendered, stub: LocalLlamaProvider.moodPrefillStub, template: c.template,
                                                                           thinking: .off, tooling: tooling) : nil
            out["local/\(c.name)"] = "window=\(windowStart) dropped=\(built.fit.droppedTurns)\n" + (stubbed ?? built.prompt)
            let toolValues = c.tools.map(\.forLocal).map(\.openAIFunction)
            let body = RemoteOpenAIProvider.requestBody(messages: [ChatMessage(role: .system, content: composed.full)] + conversation, params: params,
                                                        config: RemoteServerConfig(), thinkingOff: true, tools: toolValues)
            out["remote/\(c.name)"] = String(decoding: (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        }
        return out
    }

    /// What the window changes is the history between the system block and the newest turn; everything else is main's, byte for byte.
    /// Cases whose conversation fits the window (`short-*`) and every remote body are compared whole; for the others (`full-*`, `tool-*`:
    /// the window is now the budget's room, not 6 turns and 600 tokens) the system block and the newest turn must still be main's.
    private static func windowChanged(_ key: String) -> Bool { key.hasPrefix("local/") && !key.contains("/short-") }

    func testPromptsEqualMains() async throws {
        let got = await Self.prompts()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "prompt-golden", withExtension: "json"), "prompt-golden.json is missing from the test bundle")
        let golden = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        XCTAssertEqual(Set(golden.keys), Set(got.keys))
        let composed = PromptComposer.compose()
        for (k, v) in got.sorted(by: { $0.key < $1.key }) {
            guard Self.windowChanged(k) else { XCTAssertEqual(golden[k], v, "\(k) differs from main's"); continue }
            let old = try XCTUnwrap(golden[k])
            // The system block: the persona, and (with no tools) the mood instruction; with tools the tool section follows the suffix.
            let system = k.contains("/tool-") ? [composed.persona] : [composed.persona, composed.suffix]
            for text in system { XCTAssertTrue(v.contains(text) && old.contains(text), "\(k): the system block is main's") }
            let tail = (k.contains("/tool-") ? "thanks" : "the newest question")
            let oldTail = String(old[old.range(of: tail, options: .backwards)!.lowerBound...])
            XCTAssertTrue(v.hasSuffix(oldTail), "\(k): the newest turn and what follows it are main's")
            if k.contains("/tool-") { XCTAssertTrue(v.contains("<tool_call>") || v.contains("tool_call") || v.contains("look"), "\(k): the tool block is there") }
        }
        // The set really exercises a full window and a tool step: at the automatic size nothing of the long conversation is cut, at a small
        // size the window cuts by the room.
        XCTAssertTrue(got["local/full-qwen3-36864"]?.hasPrefix("window=0 ") == true, "36,864 holds the whole conversation")
        XCTAssertTrue(got["local/full-qwen3-1024"]?.hasPrefix("window=0 ") == false, "1,024 cuts the long conversation")
        XCTAssertTrue(got["local/tool-qwen3-36864"]?.contains("<tool_call>") == true)
        XCTAssertTrue(got["remote/tool-qwen3-36864"]?.contains("\"tools\"") == true, "the remote body carries the tools array")
    }
}
