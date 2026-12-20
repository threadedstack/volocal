import XCTest
@testable import Volocal

/// Pure-logic tests of the prompt fitter with a fake tokenizer (one token per whitespace-separated word).
// target: sim (no model, audio, thermal, lock or performance dependency)
final class PromptFitterTests: XCTestCase {
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
    private func turn(_ role: String, _ body: String) -> PromptFitter.Turn {
        .init(head: "<\(role)> ", body: body, tail: " <end>\n")
    }
    private func input(persona: String, suffix: String = "", turns: [PromptFitter.Turn]) -> PromptFitter.Input {
        .init(systemHead: "<sys> ", persona: persona, protectedSuffix: suffix, systemTail: " <end>\n",
              turns: turns, generationPrefix: "<assistant> ")
    }
    private func w(_ n: Int, _ tag: String = "w") -> String { (0..<n).map { "\(tag)\($0)" }.joined(separator: " ") }

    func testFitsUnchangedWhenUnderBudget() {
        let inp = input(persona: "be nice", turns: [turn("user", "hi there")])
        let out = PromptFitter.fit(inp, budget: 100, count: words)
        XCTAssertEqual(out.droppedTurns, 0)
        XCTAssertFalse(out.personaTruncated)
        XCTAssertFalse(out.newestTurnTruncated)
        XCTAssertEqual(out.prompt, "<sys> be nice <end>\n<user> hi there <end>\n<assistant> ")
    }

    func testDropsOldestHistoryFirstAndKeepsNewest() {
        let turns = (0..<6).map { turn($0 % 2 == 0 ? "user" : "assistant", "m\($0) " + w(20, "t\($0)_")) }
        let out = PromptFitter.fit(input(persona: "p", turns: turns), budget: 70, count: words)
        XCTAssertGreaterThan(out.droppedTurns, 0)
        XCTAssertTrue(out.prompt.contains("m5 "), "newest turn kept")
        XCTAssertFalse(out.prompt.contains("m0 "), "oldest turn dropped")
        XCTAssertTrue(out.prompt.hasPrefix("<sys> p"), "system prompt kept")
        XCTAssertLessThanOrEqual(out.tokens, 70)
    }

    func testOversizedPersonaTruncatedButSuffixKeptLast() {
        let suffix = "ALWAYS-END-WITH-MOOD-TAG"
        let inp = input(persona: w(5000), suffix: suffix, turns: [turn("user", "hello")])
        let out = PromptFitter.fit(inp, budget: 100, count: words)
        XCTAssertTrue(out.personaTruncated)
        XCTAssertLessThanOrEqual(out.tokens, 100)
        XCTAssertTrue(out.prompt.contains(suffix), "mood instruction never dropped")
        XCTAssertTrue(out.prompt.contains("hello"), "newest user turn still fits")
        // The persona is cut at its tail: its head survives, its end does not.
        XCTAssertTrue(out.prompt.contains("w0 "))
        XCTAssertFalse(out.prompt.contains("w4999"))
        XCTAssertTrue(out.prompt.hasSuffix("<assistant> "))
    }

    func testNewestTurnCutFromFrontKeepsTail() {
        let inp = input(persona: "p", turns: [turn("user", w(500))])
        let out = PromptFitter.fit(inp, budget: 60, count: words)
        XCTAssertTrue(out.newestTurnTruncated)
        XCTAssertLessThanOrEqual(out.tokens, 60)
        XCTAssertTrue(out.prompt.contains("w499"), "most recent words kept")
        XCTAssertFalse(out.prompt.contains("w0 "))
        XCTAssertTrue(out.prompt.contains(" <end>\n<assistant> "), "turn framing intact")
    }

    func testNeverDropsSystemPromptWhenHistoryDropped() {
        let turns = (0..<10).map { turn("user", w(30, "x\($0)_")) }
        let out = PromptFitter.fit(input(persona: "persona-text", turns: turns), budget: 50, count: words)
        XCTAssertTrue(out.prompt.contains("persona-text"))
    }

    // Review: a protected suffix bigger than the whole budget must still yield a prompt that fits.
    func testSuffixLargerThanBudgetIsTruncatedAndFits() {
        let suffix = w(300, "s")
        let inp = input(persona: "be nice", suffix: suffix, turns: [turn("user", "hello")])
        let out = PromptFitter.fit(inp, budget: 60, count: words)
        XCTAssertTrue(out.suffixTruncated)
        XCTAssertTrue(out.personaTruncated)
        XCTAssertLessThanOrEqual(out.tokens, 60)
        XCTAssertTrue(out.prompt.contains("s299"), "end of the instruction kept")
        XCTAssertTrue(out.prompt.contains("hello"))
    }
}
