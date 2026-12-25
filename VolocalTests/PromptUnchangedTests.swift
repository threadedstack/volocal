import XCTest
@testable import Volocal

/// C03 part 1 changes no prompt: the prompts of a fixed set of conversations, built the way `LocalLlamaProvider.run` builds
/// them (window, fitter, template), equal the ones main produced (`Resources/prompt-golden.json`, written once from main's code).
// target: sim (no model, audio, thermal, lock or performance dependency)
final class PromptUnchangedTests: XCTestCase {
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
    private func w(_ n: Int, _ tag: String) -> String { (0..<n).map { "\(tag)\($0)" }.joined(separator: " ") }
    private static let persona = "You are a friendly companion."
    private static let suffix = "\n\nBegin every reply with a mood tag."

    private static let weather = ToolSpec(name: "get_weather", description: "Weather.", schema: ToolSchema(fields: [ToolField(name: "city", kind: .string)]))
    private static let call = ToolCall(id: "c1", name: "get_weather", args: [ToolArg(key: "city", value: .string("Paris"))])

    private func exchanges(_ n: Int, words per: Int = 40) -> [ChatMessage] {
        (0..<n).flatMap { i in [ChatMessage(role: .user, content: "q\(i) " + w(per, "u\(i)_")), ChatMessage(role: .assistant, content: "[mood:happy:2] a\(i) " + w(per, "a\(i)_"))] }
    }

    /// The conversations of the set.
    private var cases: [(name: String, template: ChatTemplate, messages: [ChatMessage], tools: [ToolSpec])] {
        let short = exchanges(2) + [ChatMessage(role: .user, content: "hello again")]
        let full = exchanges(14) + [ChatMessage(role: .user, content: "the newest question")]
        let toolStep: [ChatMessage] = exchanges(2) + [
            ChatMessage(role: .user, content: "what is the weather in Paris"),
            ChatMessage(role: .assistant, content: "", toolCalls: [Self.call]),
            ChatMessage(role: .tool, content: "sunny", toolCallID: "c1"),
            ChatMessage(role: .assistant, content: "[mood:happy:2] It is sunny."),
            ChatMessage(role: .user, content: "thanks")]
        return [("short-qwen3", ChatTemplates.qwen3, short, []),
                ("full-qwen3", ChatTemplates.qwen3, full, []),
                ("full-gemma", ChatTemplates.gemma, full, []),
                ("full-llama3", ChatTemplates.llama3, full, []),
                ("tool-qwen3", ChatTemplates.qwen3, toolStep, [Self.weather]),
                ("tool-llama3", ChatTemplates.llama3, toolStep, [Self.weather])]
    }

    private func format(for t: ChatTemplate) -> any ToolFormat {
        t.id == ChatTemplates.llama3.id ? Llama3ToolFormat() : HermesToolFormat()
    }

    /// The slice of `LocalLlamaProvider.run` that decides what the prompt contains: window, fitter, template.
    private func prompt(_ c: (name: String, template: ChatTemplate, messages: [ChatMessage], tools: [ToolSpec])) async -> (prompt: String, windowStart: Int) {
        let tooling = c.tools.isEmpty ? nil : ToolPrompt(format: format(for: c.template), tools: c.tools)
        let counts = await ContextBudget.messageTokens(c.messages, tokenizer: "fake", imageTokens: { _ in 0 }, count: { self.words($0) })
        let start = HistoryWindow.start(roles: c.messages.map(\.role), tokens: counts, config: HistoryWindow.Config())
        let chat = Array(c.messages[start...])
        let fit = PromptFitter.fit(c.template.fitInput(persona: Self.persona, protectedSuffix: Self.suffix, history: chat, thinking: .off, tooling: tooling),
                                   budget: 3000, count: words)
        var rendered = [ChatMessage(role: .system, content: fit.persona + fit.suffix)]
        for t in fit.turns { rendered.append(chat[t.source]) }
        return (c.template.render(rendered, addGenerationPrompt: true, thinking: .off, tooling: tooling), start)
    }

    private var sourceURL: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/prompt-golden.json") }

    func testPromptsEqualMains() async throws {
        var got: [String: String] = [:]
        var starts: [String: Int] = [:]
        for c in cases { let p = await prompt(c); got[c.name] = p.prompt; starts[c.name] = p.windowStart }
        XCTAssertGreaterThan(starts["full-qwen3"] ?? 0, 0, "the window-full conversation really is cut")
        XCTAssertGreaterThan(got["tool-qwen3"]?.components(separatedBy: "get_weather").count ?? 0, 1, "the tool step is in the prompt")
        guard let url = Bundle(for: Self.self).url(forResource: "prompt-golden", withExtension: "json"), let data = try? Data(contentsOf: url) else {
            // First run on main's prompt code (Simulator only): write the file next to the sources.
            try JSONSerialization.data(withJSONObject: got, options: [.sortedKeys, .prettyPrinted]).write(to: sourceURL)
            return XCTFail("golden written from the current code; regenerate the project and re-run")
        }
        let golden = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(Set(golden.keys), Set(got.keys))
        for (k, v) in got { XCTAssertEqual(golden[k], v, "prompt \(k) differs from main's") }
    }

    /// The counts the window uses are the same whether or not a message carries a cached count.
    func testCachedCountsGiveTheSamePrompt() async throws {
        for var c in cases {
            let fresh = await prompt(c)
            c.messages = c.messages.map { var m = $0; m.tokens = words(m.content); m.tokenizer = "fake"; return m }
            let cached = await prompt(c)
            XCTAssertEqual(fresh.prompt, cached.prompt, c.name)
            XCTAssertEqual(fresh.windowStart, cached.windowStart, c.name)
        }
    }
}
