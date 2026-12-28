import XCTest
@testable import Volocal

// target: sim (pure arithmetic over an injected tokenizer and the chat template: no model, audio, thermal, lock or performance dependency)
/// The pass after a tool result reads only the step: the window starts where the pass that made the call started, so the prompt it reads
/// begins with the first pass's prompt (the checkpoint's hash holds), when the result is bounded by the free cells less the step's own cells.
@MainActor
final class ToolStepWindowTests: XCTestCase {
    private static func count(_ s: String) -> Int { (s.utf8.count + 3) / 4 }
    private let tools = [LookTool().spec.forLocal]
    private var tooling: ToolPrompt { ToolPrompt(format: HermesToolFormat(), tools: tools) }
    private let call = ToolCall(id: "call_1", name: "search_memory", args: [ToolArg(key: "query", value: .string("the dog"))])
    private let callText = "<tool_call>\n{\"name\": \"search_memory\", \"arguments\": {\"query\": \"the dog\"}}\n</tool_call>"

    private func history() -> [ChatMessage] {
        (0..<40).flatMap { i in
            [ChatMessage(role: .user, content: "q\(i) " + (0..<30).map { "u\(i)_\($0)" }.joined(separator: " ")),
             ChatMessage(role: .assistant, content: "[mood:happy:2] a\(i) " + (0..<30).map { "a\(i)_\($0)" }.joined(separator: " "))]
        } + [ChatMessage(role: .user, content: "what is my dog called?")]
    }

    private func assemble(_ conv: [ChatMessage], limit: Int) async -> LocalLlamaProvider.Assembled {
        let composed = PromptComposer.compose()
        return await LocalLlamaProvider.assemble(
            conversation: conv, counts: conv.map { Self.count($0.content) }, hint: 0, room: 1_000_000, persona: composed.persona, protectedSuffix: composed.suffix,
            renderTools: tools, tooling: tooling, template: ChatTemplates.qwen3, thinking: .off, onWindow: { _, _ in }, reserve: { 0 }, imageTokens: { _ in 0 },
            fit: { input, reserve in PromptFitter.fit(input, budget: max(8, limit - reserve), count: Self.count) }, limit: limit, promptTokens: { Self.count($0) })
    }

    private func stepCells() -> Int {
        LocalLlamaProvider.toolStepCells(template: ChatTemplates.qwen3, thinking: .off, tooling: tooling, calls: [call], callText: callText, stub: nil, count: Self.count)
    }

    func testTheStepCellsAreWhatTheCallAndTheResultEntriesAddToThePrompt() {
        let cells = stepCells()
        XCTAssertGreaterThan(cells, Self.count(callText), "the call's text and the framing of both entries")
        let longer = LocalLlamaProvider.toolStepCells(template: ChatTemplates.qwen3, thinking: .off, tooling: tooling, calls: [call, call], callText: callText + callText, stub: nil, count: Self.count)
        XCTAssertGreaterThan(longer, cells, "a second call adds its text and its result entry")
        let spoken = LocalLlamaProvider.toolStepCells(template: ChatTemplates.qwen3, thinking: .off, tooling: tooling, calls: [call], callText: callText, prose: "[mood:happy:2] Let me look that up for you.", stub: nil, count: Self.count)
        XCTAssertGreaterThan(spoken, cells, "the text written before the call is in the assistant entry")
    }

    func testAResultWithinTheFreeCellsLessTheStepKeepsTheWindowAndThePrefix() async {
        let conv = history()
        let wide = await assemble(conv, limit: 1_000_000)
        // The first pass fills the window: its limit is its own prompt plus the cells the step and a result take.
        let probe = await assemble(conv, limit: Self.count(wide.prompt) - 400)
        let first = probe.tokens
        let resultTokens = 12
        let result = String(repeating: "x", count: resultTokens * 4)
        let limit = first + stepCells() + resultTokens + 2
        let pass1 = await assemble(conv, limit: limit)
        XCTAssertEqual(pass1.fit.droppedTurns, probe.fit.droppedTurns, "the limit is the first pass's prompt and the room of the step")
        let free = limit - pass1.tokens
        XCTAssertGreaterThanOrEqual(free - stepCells(), resultTokens, "the result is within the free cells less the step")
        let stepped = conv + [ChatMessage(role: .assistant, content: "", toolCalls: [call], toolCallText: callText), ChatMessage(role: .tool, content: result, toolCallID: call.id)]
        let pass2 = await assemble(stepped, limit: limit)
        XCTAssertEqual(pass2.fit.droppedTurns, pass1.fit.droppedTurns, "the window did not move: only the step is read")
        XCTAssertEqual(pass2.fit.turns.first?.source, pass1.fit.turns.first?.source)
        let generationPrompt = ChatTemplates.qwen3.render(Array(pass1.rendered), addGenerationPrompt: false, thinking: .off, tooling: tooling)
        XCTAssertTrue(pass2.prompt.hasPrefix(generationPrompt), "the second prompt begins with the first one's text")
    }

    func testAResultOverTheFreeCellsMovesTheWindowAndLosesThePrefix() async {
        let conv = history()
        let probe = await assemble(conv, limit: 6_000)
        let limit = probe.tokens + 8
        let pass1 = await assemble(conv, limit: limit)
        let big = String(repeating: "x", count: (stepCells() + 400) * 4)
        let stepped = conv + [ChatMessage(role: .assistant, content: "", toolCalls: [call], toolCallText: callText), ChatMessage(role: .tool, content: big, toolCallID: call.id)]
        let pass2 = await assemble(stepped, limit: limit)
        XCTAssertGreaterThan(pass2.fit.droppedTurns, pass1.fit.droppedTurns, "without the bound the window slides, the cost the bound avoids")
    }

    private func memoryTool(free: Int, cells: Int, calls: Int) -> MemoryTool {
        MemoryTool(sources: MemoryTool.Sources(search: { _, _, _, _ in [] }, freeCells: { free }, readSpeed: { nil }, longestWait: { nil }, tokens: { $0.count },
                                               stepCells: { (cells, calls) }))
    }

    func testTheResultIsBoundedByTheFreeCellsLessTheStepSharedAmongTheCalls() async {
        let one = await memoryTool(free: 100, cells: 60, calls: 1).bound()
        XCTAssertEqual(one, 40)
        let two = await memoryTool(free: 100, cells: 60, calls: 2).bound()
        XCTAssertEqual(two, 20)
        let tight = await memoryTool(free: 50, cells: 60, calls: 1).bound()
        XCTAssertEqual(tight, 50, "free cells that are not even the step's are all there is to bound by")
        let plain = await memoryTool(free: 100, cells: 0, calls: 1).bound()
        XCTAssertEqual(plain, 100, "a call outside a step is bounded as before")
    }
}
