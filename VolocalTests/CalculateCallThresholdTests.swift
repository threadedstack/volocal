import XCTest
@testable import Volocal

// target: sim (counts over the committed calibration table: no model, audio or performance dependency)
/// The call threshold of the offer that holds `calculate` (calculate plan, section 9), recomputed from the table committed in
/// `VolocalTests/Resources/calculate-call-calibration.json` (`scripts/calc-calibrate.py`: `tool_decide` on the iPhone with the model loaded).
final class CalculateCallThresholdTests: XCTestCase {
    private struct Row: Decodable { let set: String; let group: String; let expect: String; let p: Double; let text: String }
    private struct Value: Decodable { let value: Double }
    private struct Table: Decodable {
        let model: String
        let threshold: Value
        let lookLastThreshold: Value
        let lookFirstThreshold: Value
        let table: [String: [Row]]
    }
    private struct Phrase: Decodable { let text: String; let expect: String }

    private func load() throws -> Table {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "calculate-call-calibration", withExtension: "json"), "calculate-call-calibration.json is missing from the test bundle")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: file))
    }
    private func phrases(_ name: String) throws -> [String: [Phrase]] {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"), "\(name).json is missing from the test bundle")
        return try JSONDecoder().decode([String: [Phrase]].self, from: Data(contentsOf: file))
    }

    private let memory = ToolSpec(name: "search_memory", description: "", schema: .none)
    private let knowledge = ToolSpec(name: "knowledge_search", description: "", schema: .none)
    private let calculate = ToolSpec(name: "calculate", description: "", schema: .none)
    private let look = ToolSpec(name: "look", description: "", schema: .none)

    private func shares(_ rows: [Row], at th: Double) -> (calls: Int, positives: Int, falseCalls: Int, nones: Int) {
        let pos = rows.filter { $0.expect != "none" }, neg = rows.filter { $0.expect == "none" }
        return (pos.filter { $0.p >= th }.count, pos.count, neg.filter { $0.p >= th }.count, neg.count)
    }

    /// The rule (the memory work's and K05's): on core and calibration, the value (steps of 0.01) with the largest gap between the share of the
    /// phrases that should call that do and the share of the `none` phrases that do; ties go to the higher value. Held-out phrases never choose.
    private func fitted(_ rows: [Row]) -> Double {
        let fit = rows.filter { $0.group != "heldout" }
        var best = (gap: -Double.infinity, value: 0.0)
        for i in 1...99 {
            let v = Double(i) / 100
            let s = shares(fit, at: v)
            let gap = Double(s.calls) / Double(s.positives) - Double(s.falseCalls) / Double(s.nones)
            if gap >= best.gap - 1e-12 { best = (gap, v) }
        }
        return best.value
    }

    /// The expectation of a row of knowledge-phrases.json in this table: its sums expect `calculate`.
    static let sums: Set<String> = ["What's two plus two?", "What's the square root of 144?", "What's seven times eight?", "Add 125 and 380."]

    func testTheTableHoldsTheCommittedPhrasesForEveryOffer() throws {
        let t = try load()
        XCTAssertEqual(t.model, "volocal-v4")
        XCTAssertEqual(Set(t.table.keys), ["three-tools", "look-last", "look-first"])
        let knowledgePhrases = try phrases("knowledge-phrases"), sumPhrases = try phrases("calculate-phrases"), cameraPhrases = try phrases("tool-phrases")
        XCTAssertEqual(sumPhrases.mapValues(\.count), ["calibration": 12, "heldout": 8])
        XCTAssertTrue(sumPhrases.values.joined().allSatisfy { $0.expect == "calculate" })
        XCTAssertTrue(Self.sums.isSubset(of: Set(knowledgePhrases.values.joined().map(\.text))))
        XCTAssertTrue(knowledgePhrases.values.joined().contains { $0.text == "Translate hello into Spanish." && $0.expect == "none" })
        for (name, rows) in t.table {
            XCTAssertTrue(rows.allSatisfy { $0.set == name }, name)
            let withLook = name != "three-tools"
            var want: [String] = []
            for g in ["core", "calibration", "heldout"] {
                for p in knowledgePhrases[g] ?? [] { want.append("\(g)|\(Self.sums.contains(p.text) ? "calculate" : p.expect)|\(p.text)") }
                for p in sumPhrases[g] ?? [] { want.append("\(g)|calculate|\(p.text)") }
                if withLook { for p in cameraPhrases[g] ?? [] where p.expect == "look" { want.append("\(g)|look|\(p.text)") } }   // the camera phrases belong to `look`: only the offers that hold it
            }
            XCTAssertEqual(rows.map { "\($0.group)|\($0.expect)|\($0.text)" }, want, "\(name) holds the phrases of the three files, in order")
        }
    }

    func testTheConstantIsTheValueTheRuleGivesOnTheCommittedTable() throws {
        let t = try load()
        let rows = try XCTUnwrap(t.table["three-tools"])
        XCTAssertEqual(NativeToolCalling.calculateOfferThreshold, fitted(rows), "the rule's value on core and calibration")
        XCTAssertEqual(t.threshold.value, NativeToolCalling.calculateOfferThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge, calculate]), NativeToolCalling.calculateOfferThreshold)
    }

    /// With `look` on offer the default cut-off would call on a smaller share of the phrases that belong to the three always-on tools than the three-tool offer does at its
    /// value, so each order has its own value, the rule's on its own table (the camera phrases count as should-call there).
    func testEachOrderOfTheOfferWithLookHasItsOwnValueBecauseTheDefaultCallsLess() throws {
        let t = try load()
        let three = try XCTUnwrap(t.table["three-tools"])
        let base = shares(three, at: NativeToolCalling.calculateOfferThreshold)
        for (name, tools, value, constant) in [("look-last", [memory, knowledge, calculate, look], t.lookLastThreshold.value, NativeToolCalling.calculateLookLastThreshold),
                                               ("look-first", [look, memory, knowledge, calculate], t.lookFirstThreshold.value, NativeToolCalling.calculateLookFirstThreshold)] {
            let rows = try XCTUnwrap(t.table[name])
            let own = shares(rows.filter { $0.expect != "look" }, at: NativeToolCalling.openerThreshold)
            XCTAssertLessThan(Double(own.calls) / Double(own.positives), Double(base.calls) / Double(base.positives), "\(name): the default is worse, so the order has its own value")
            XCTAssertEqual(constant, fitted(rows), name)
            XCTAssertEqual(value, constant, name)
            XCTAssertEqual(NativeToolCalling.threshold(for: tools), constant, name)
        }
    }

    func testTheThresholdFollowsTheOfferedTools() {
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory]), NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge]), NativeToolCalling.knowledgeOfferThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [calculate]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [calculate, knowledge, memory]), NativeToolCalling.openerThreshold, "only the exact offer has the value")
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge, calculate]), 0.73)
    }
}
