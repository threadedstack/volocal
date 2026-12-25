import XCTest
@testable import Volocal

/// C03 part 1 with a model loaded (runs on the iPhone, where the app container holds the model): the snapshot's system and tool
/// terms follow the current settings, not the last prompt's, and the tool term is the whole rendered section.
@MainActor
final class ContextBudgetModelTests: XCTestCase {
    private func provider() async throws -> LocalLlamaProvider {
        let p = LocalLlamaProvider()
        try await p.loadModel(path: try XCTUnwrap(ModelRegistry.llmModelPath, "Qwen3.5-2B GGUF missing from the app container"))
        var s = SamplingParams.voiceDefault
        s.temperature = 0; s.topK = 1; s.maxTokens = 8
        p.setSampling(s)
        p.persona = "You are terse."
        return p
    }

    private func turn(_ p: LocalLlamaProvider, _ text: String) async throws {
        for try await _ in p.streamResponse(messages: [ChatMessage(role: .user, content: text)], params: p.sampling) {}
    }

    func testSystemAndToolTermsFollowTheCurrentSettings() async throws {
        let p = try await provider()
        try await turn(p, "Say hi.")
        let a = await p.budgetSnapshot()
        XCTAssertTrue(a.measured)
        XCTAssertGreaterThan(a.budget.history, 0)
        p.persona = String(repeating: "You are a very talkative companion. ", count: 12)
        let b = await p.budgetSnapshot()
        XCTAssertGreaterThan(b.budget.system, a.budget.system, "sys follows the persona now, not the last prompt's")
        XCTAssertEqual(b.budget.template, a.budget.template, "T is the last prompt's own overhead")
        XCTAssertEqual(b.budget.history, a.budget.history)
        XCTAssertEqual(a.budget.tools, 0)
        p.promptTools = [LookTool().spec]
        let c = await p.budgetSnapshot()
        let json = await p.context?.tokenCount(ToolFormats.toolsJSON([LookTool().spec.forLocal]).joined(separator: "\n")) ?? 0
        XCTAssertGreaterThanOrEqual(c.budget.tools, json, "the rendered section is at least the JSON of the tools")
        XCTAssertGreaterThan(c.budget.system, 0)
    }
}
