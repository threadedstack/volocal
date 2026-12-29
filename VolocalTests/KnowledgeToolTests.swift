import XCTest
@testable import Volocal

// target: sim
final class KnowledgeToolTests: XCTestCase {
    static let literal = #"{"type": "function", "function": {"name": "knowledge_search", "description": "Look up facts and general knowledge, like an encyclopedia. Searches the web, or an offline encyclopedia when there is no connection. Call it for any question about facts, and to check whether something is true. Do not call it for sums, chat, opinions, or things another tool does.", "parameters": {"type": "object", "properties": {"query": {"type": "string"}}, "required": ["query"]}}}"#

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var web = 0, offline = 0
        func hitWeb() { lock.lock(); web += 1; lock.unlock() }
        func hitOffline() { lock.lock(); offline += 1; lock.unlock() }
    }
    struct Boom: Error {}

    let hit = [KnowledgeResult(title: "Everest", text: "Mount Everest is 8,848 metres high.")]

    func tool(ready: Bool = true, web: (@Sendable (String) async throws -> [KnowledgeResult])? = nil,
              offline: (@Sendable (String) async throws -> [KnowledgeResult]?)? = nil, rec: Recorder = Recorder()) -> KnowledgeTool {
        KnowledgeTool(sources: .init(webReady: { ready },
                                     web: { q in rec.hitWeb(); if let web { return try await web(q) }; throw Boom() },
                                     offline: { q in rec.hitOffline(); if let offline { return try await offline(q) }; return nil }))
    }
    func call(_ q: String = "how tall is everest") -> ToolCall { ToolCall(name: "knowledge_search", args: [ToolArg(key: "query", value: .string(q))]) }
    func run(_ t: KnowledgeTool, _ q: String = "how tall is everest") async -> ToolResult { await t.run(call(q), context: ToolContext()) }

    func testRenderedDefinitionIsTheLiteral() {
        XCTAssertEqual(ToolJSON.dumps(KnowledgeTool(sources: .init(webReady: { true }, web: { _ in [] }, offline: { _ in nil })).spec.forLocal.openAIFunction), Self.literal)
    }

    func testFlags() async {
        let t = tool()
        XCTAssertFalse(t.final)
        XCTAssertFalse(t.needsNetwork)
        XCTAssertEqual(t.maxResultChars, Int.max)
        XCTAssertNil(t.timeout)
        let on = await t.enabled
        XCTAssertTrue(on)
    }

    func testFiveCases() async {
        let line = #"{"source": "web", "results": [{"title": "Everest", "text": "Mount Everest is 8,848 metres high."}]}"#
        var r = await run(tool(web: { [hit] _ in hit }))
        XCTAssertEqual(r.kind, .ok); XCTAssertEqual(r.text, line)
        r = await run(tool(web: { _ in [] }))
        XCTAssertEqual(r.text, #"{"source": "web", "results": []}"#)
        r = await run(tool(offline: { [hit] _ in hit }))
        XCTAssertEqual(r.text, #"{"source": "offline", "results": [{"title": "Everest", "text": "Mount Everest is 8,848 metres high."}]}"#)
        r = await run(tool(offline: { _ in [] }))
        XCTAssertEqual(r.kind, .ok); XCTAssertEqual(r.text, #"{"source": "offline", "results": []}"#)
        r = await run(tool())
        XCTAssertEqual(r.kind, .error); XCTAssertEqual(r.text, #"{"error": "no connection, no offline knowledge installed"}"#)
        r = await run(tool(offline: { _ in throw Boom() }))
        XCTAssertEqual(r.kind, .error); XCTAssertEqual(r.text, #"{"error": "no connection, no offline knowledge installed"}"#)
    }

    func testWebWorksWithNoMatchNeverTouchesThePacks() async {
        let rec = Recorder()
        let r = await run(tool(web: { _ in [] }, offline: { [hit] _ in hit }, rec: rec))
        XCTAssertEqual(r.text, #"{"source": "web", "results": []}"#)
        XCTAssertEqual(rec.web, 1); XCTAssertEqual(rec.offline, 0)
    }

    func testEveryUnreachableCauseReachesThePacks() async {
        let causes: [Error] = [BraveSearch.Failure.timeout, BraveSearch.Failure.transport("x"), BraveSearch.Failure.status(401), BraveSearch.Failure.status(429),
                               BraveSearch.Failure.status(500), BraveSearch.Failure.unreadable, BraveSearch.Failure.embedding, BraveSearch.Failure.noKey, Boom()]
        for e in causes {
            let rec = Recorder()
            let r = await run(tool(web: { _ in throw e }, offline: { [hit] _ in hit }, rec: rec))
            XCTAssertTrue(r.text?.hasPrefix(#"{"source": "offline""#) == true, "\(e)")
            XCTAssertEqual(rec.offline, 1)
        }
    }

    func testNoKeyOrOfflineSkipsTheWeb() async {
        let rec = Recorder()
        let r = await run(tool(ready: false, offline: { [hit] _ in hit }, rec: rec))
        XCTAssertTrue(r.text?.hasPrefix(#"{"source": "offline""#) == true)
        XCTAssertEqual(rec.web, 0)
    }

    func testAtMostThreeResultsAndTheLineIsNeverTruncated() async throws {
        let long = String(repeating: "word ", count: 55)
        let many = (0..<5).map { KnowledgeResult(title: "T\($0)", text: long) }
        let r = await run(tool(web: { _ in many }))
        let v = try XCTUnwrap(ToolJSON.parse(r.text ?? ""))
        guard case .object(let o) = v, case .array(let a)? = o.first(where: { $0.key == "results" })?.value else { return XCTFail("shape") }
        XCTAssertEqual(a.count, 3)
        let loop = await MainActor.run { () -> ToolLoop in let reg = ToolRegistry(); reg.register(tool(web: { _ in many })); return ToolLoop(registry: reg) }
        let out = await loop.run([call()], context: ToolContext())
        XCTAssertFalse(out[0].text?.contains("truncated") ?? true)
        XCTAssertEqual(out[0].text, r.text)
    }

    func testTwoCallsInOneStepGiveTwoResultsInCallOrder() async {
        let t = tool(web: { q in [KnowledgeResult(title: q, text: "a b c")] })
        let loop = await MainActor.run { () -> ToolLoop in let reg = ToolRegistry(); reg.register(t); return ToolLoop(registry: reg) }
        let out = await loop.run([call("first"), call("second")], context: ToolContext())
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].text?.contains(#""title": "first""#) == true)
        XCTAssertTrue(out[1].text?.contains(#""title": "second""#) == true)
    }

    func testAYearInThePassageIsSentUnchanged() async {
        let text = "As of 2025, the city has a population of 4.2 million people living across its districts, suburbs and the surrounding towns."
        let r = await run(tool(web: { _ in [KnowledgeResult(title: "City", text: text)] }))
        XCTAssertTrue(r.text?.contains(text) == true)
    }

    /// The section of the prompt that offers the two tools of the normal state, pinned: the file is what `validation/c03-budget.sh` compares the phone's
    /// rendered section with. The tool section of the memory tool alone stays pinned by `MemoryToolTests`.
    @MainActor func testTheToolSectionOfThePromptIsPinned() throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "knowledge-tool-section", withExtension: "txt"), "knowledge-tool-section.txt is missing from the test bundle")
        let golden = try String(contentsOf: file, encoding: .utf8)
        let p = VoicePipeline()
        XCTAssertEqual(Qwen35ToolFormat().systemBlock([p.memoryTool.spec, p.knowledgeTool.spec]), golden)
        XCTAssertTrue(golden.contains(Self.literal))
    }

    @MainActor func testTheOfferedToolsIncludeKnowledgeSearchAfterTheMemoryTool() {
        let p = VoicePipeline()
        p.lookAvailable = { false }
        XCTAssertEqual(p.toolRegistry.enabledSpecs().map(\.name), ["search_memory", "knowledge_search", "calculate"])
        p.lookAvailable = { true }
        XCTAssertEqual(p.toolRegistry.enabledSpecs().map(\.name), ["look", "search_memory", "knowledge_search", "calculate"])
    }
}
