import XCTest
@testable import Volocal

// target: sim (pure rendering, selection and cut order: no model, audio, thermal, lock or performance dependency)
/// The memory block of context plan 4.2 and the assembler that picks what it shows.
final class MemoryBlockTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
    private func day(_ n: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(n) * 86_400) }

    private func entry(_ level: MemoryEntry.Level, _ first: Int64, _ last: Int64, _ text: String, days: ClosedRange<Int>? = nil) -> MemoryEntry {
        let d = days ?? Int(first)...Int(last)
        return MemoryEntry(id: UUID(), level: level, startTs: day(d.lowerBound), endTs: day(d.upperBound), firstSeq: first, lastSeq: last, text: text)
    }
    private func fact(_ text: String, seq: Int64, d: Int = 0) -> MemoryFact { MemoryFact(id: UUID(), text: text, sourceSeq: seq, ts: day(d)) }

    private func block(_ entries: [MemoryEntry], _ facts: [MemoryFact] = [], cut: Int64, allowed: Int = .max) -> MemoryBlock {
        ContextAssembler.block(entries: entries, facts: facts, firstVerbatimSeq: cut, allowed: allowed, timeZone: utc, cost: words)
    }

    private func resource(_ name: String) throws -> String {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension), "\(name) is missing from the test bundle")
        return try String(contentsOf: file, encoding: .utf8)
    }

    // MARK: Wording

    func testTheBlockWordingIsPinnedByTheResourceFile() throws {
        let entries = [entry(.note, 1, 4, "The user, Dana, has a dog Biscuit who turns 7 on June 3.", days: 0...0),
                       entry(.note, 5, 9, "They talked about a trip to Lisbon.", days: 1...2)]
        let facts = [fact("I'm Dana", seq: 1, d: 0), fact("my dog Biscuit turns 7 on June 3", seq: 2, d: 0)]
        let b = block(entries, facts, cut: 20)
        XCTAssertEqual(b.text, try resource("memory-block.txt"))
        XCTAssertEqual(b.part, PromptComposer.separator + b.text, "the block follows the rules and precedes the instruction")
    }

    // MARK: Never a note with the turns it covers

    func testAnEntryReachingIntoTheVerbatimExchangesIsNeverShown() {
        let covered = entry(.note, 5, 12, "covers rows 5 to 12")
        let before = entry(.note, 1, 4, "before the cut")
        let b = block([before, covered], cut: 10)
        XCTAssertEqual(b.entries.map(\.id), [before.id])
        XCTAssertFalse(b.text.contains("covers rows 5 to 12"))
    }

    func testAnEntryEndingExactlyBeforeTheCutIsShownAndOneEndingAtTheCutIsNot() {
        let n = entry(.note, 1, 9, "ends just before")
        XCTAssertEqual(block([n], cut: 10).entries.map(\.id), [n.id])
        XCTAssertTrue(block([n], cut: 9).isEmpty, "last_seq 9 is not below 9")
    }

    func testForEveryCutNoShownEntryReachesTheVerbatimRowsAndNoStretchIsShownTwice() {
        var entries: [MemoryEntry] = []
        for i in 0..<8 { entries.append(entry(.note, Int64(i * 5 + 1), Int64(i * 5 + 5), "note \(i)")) }
        entries += [entry(.day, 1, 20, "day one"), entry(.day, 21, 40, "day two"), entry(.period, 1, 40, "whole period")]
        for cut in Int64(1)...45 {
            let shown = block(entries, cut: cut).entries
            for e in shown { XCTAssertLessThan(e.lastSeq, cut, "cut \(cut)") }
            for (i, x) in shown.enumerated() { for y in shown[(i + 1)...] { XCTAssertFalse(x.overlaps(y), "cut \(cut): a stretch twice") } }
        }
    }

    func testEachStretchIsShownAtItsHighestFinishedLevelAndTheLowerOnesFillTheRest() {
        var notes: [MemoryEntry] = []
        for i in 0..<4 { notes.append(entry(.note, Int64(i * 10 + 1), Int64(i * 10 + 10), "n\(i)")) }
        let day = entry(.day, 1, 20, "day over n0 and n1")
        let all = notes + [day]
        let b = block(all, cut: 41)
        XCTAssertEqual(b.entries.map { $0.text }, ["day over n0 and n1", "n2", "n3"])
        // The day reaches into the verbatim exchanges at cut 15: its notes that end before it fill in.
        XCTAssertEqual(block(all, cut: 15).entries.map { $0.text }, ["n0"])
    }

    func testEveryFactIsShownOldestFirst() {
        let b = block([], [fact("later", seq: 12, d: 2), fact("long ago", seq: 3, d: 1)], cut: 10)
        XCTAssertEqual(b.facts.map(\.text), ["long ago", "later"])
    }

    func testTheSpansAreTheRowsThatSearchLeavesOut() {
        let n = entry(.note, 3, 8, "x")
        let f = fact("y", seq: 2)
        XCTAssertEqual(block([n], [f], cut: 20).spans, [3...8, 2...2])
    }

    // MARK: The cut: oldest summaries and notes first, then oldest facts; no share, no cap

    func testTheWholeBlockIsShownWhenItFits() {
        let entries = (1...5).map { entry(.note, Int64($0), Int64($0), "note number \($0)") }
        let facts = [fact("fact one", seq: 1), fact("fact two", seq: 2)]
        let b = block(entries, facts, cut: 100, allowed: 10_000)
        XCTAssertEqual(b.entries.count, 5); XCTAssertEqual(b.facts.count, 2)
        XCTAssertEqual(b.cutEntries, 0); XCTAssertEqual(b.cutFacts, 0)
    }

    func testTheOldestEntriesGoFirstAndTheFewestThatMakeItFit() {
        let entries = (1...6).map { entry(.note, Int64($0), Int64($0), "note number \($0)") }
        let facts = [fact("a fact", seq: 1)]
        let whole = block(entries, facts, cut: 100)
        let roomForFour = words(MemoryBlock(entries: Array(entries.suffix(4)), facts: facts, timeZone: utc).text)
        let b = block(entries, facts, cut: 100, allowed: roomForFour)
        XCTAssertEqual(b.entries.map(\.text), (3...6).map { "note number \($0)" }, "the newest stay")
        XCTAssertEqual(b.facts.count, 1, "facts are cut only after every entry")
        XCTAssertEqual(b.cutEntries, 2)
        XCTAssertLessThanOrEqual(words(b.text), roomForFour)
        XCTAssertGreaterThan(words(whole.text), roomForFour)
    }

    func testFactsGoOnlyAfterEveryEntryIsGoneOldestFirst() {
        let entries = [entry(.note, 1, 1, "only note")]
        let facts = (1...5).map { fact("fact \($0) text", seq: Int64($0), d: $0) }
        let roomForTwoFacts = words(MemoryBlock(entries: [], facts: Array(facts.suffix(2)), timeZone: utc).text)
        let b = block(entries, facts, cut: 100, allowed: roomForTwoFacts)
        XCTAssertTrue(b.entries.isEmpty)
        XCTAssertEqual(b.facts.map(\.text), ["fact 4 text", "fact 5 text"])
        XCTAssertEqual(b.cutFacts, 3)
    }

    func testNothingIsShownWithNoRoom() {
        XCTAssertTrue(block([entry(.note, 1, 1, "x")], [fact("y", seq: 1)], cut: 9, allowed: 0).isEmpty)
        XCTAssertTrue(block([entry(.note, 1, 1, "x")], cut: 9, allowed: -5).isEmpty)
    }

    func testDroppingTheOldestLineTakesEntriesThenFactsAndTheirHeaders() {
        var part: String? = PromptComposer.separator + MemoryBlock.render(entries: [entry(.note, 1, 1, "first", days: 0...0), entry(.note, 2, 2, "second", days: 1...1)],
                                                                          facts: [fact("f1", seq: 1), fact("f2", seq: 2)], timeZone: utc)
        var seen: [String] = []
        while let p = part, !p.isEmpty { seen.append(p); part = MemoryBlock.droppingOldestLine(of: p) }
        XCTAssertEqual(seen.count, 4)
        XCTAssertFalse(seen[1].contains("first")); XCTAssertTrue(seen[1].contains("second"))
        XCTAssertFalse(seen[2].contains("Earlier:")); XCTAssertTrue(seen[2].contains("- f1"))
        XCTAssertFalse(seen[3].contains("- f1")); XCTAssertTrue(seen[3].contains("- f2"))
        XCTAssertEqual(part, "")
        XCTAssertNil(MemoryBlock.droppingOldestLine(of: ""))
    }

    // MARK: The window and the block settle together

    func testSettleConvergesToAStartWhoseBlockFits() {
        // Ten exchanges of 150 tokens in a room of 1000; every exchange that leaves adds 30 tokens of block (none at the start).
        let start: (Int) -> Int = { mem in max(0, Int((Double(1500 - (1000 - mem)) / 150).rounded(.up))) }
        let memory: (Int) -> Int = { $0 * 30 }
        let r = ContextAssembler.settle(initial: 0, limit: 10, start: start, memory: memory)
        XCTAssertEqual(r.start, 5)
        XCTAssertEqual(r.memory, memory(r.start))
        XCTAssertEqual(start(r.memory), r.start)
    }

    func testSettleNeverMovesTheStartBack() {
        let r = ContextAssembler.settle(initial: 500, limit: 5, start: { _ in 3 }, memory: { _ in 0 })
        XCTAssertEqual(r.start, 3)
    }

    // MARK: Covered exchanges

    func testCoveredExchangesAreTheLeadingOnesAtOrBelowTheLastNotedRow() {
        XCTAssertEqual(ContextAssembler.coveredExchanges(lastSeqs: [4, 8, 12, 16], coveredThrough: 9), 2)
        XCTAssertEqual(ContextAssembler.coveredExchanges(lastSeqs: [4, 8], coveredThrough: 0), 0)
        XCTAssertEqual(ContextAssembler.coveredExchanges(lastSeqs: [4, nil, 12], coveredThrough: 99), 1, "an exchange with no row is not covered, and ends the count")
        XCTAssertEqual(ContextAssembler.coveredThrough([entry(.note, 1, 4, "a"), entry(.day, 1, 9, "b")]), 9)
    }
}
