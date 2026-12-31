import XCTest
@testable import Volocal

// target: sim (counts over the committed calibration table: no model, audio or performance dependency)
/// The call threshold of the offers that hold `knowledge_search` (knowledge search plan, section 2, "When the model calls it"), recomputed from the
/// table committed in `docs/ai/evidence/T04/call-calibration.json` (its `knowledge` part: `tool_decide` on the iPhone with Volocal v5 loaded).
final class KnowledgeCallThresholdTests: XCTestCase {
    private struct Row: Decodable { let set: String; let group: String; let expect: String; let p: Double; let text: String }
    private struct Value: Decodable { let value: Double }
    private struct Knowledge: Decodable {
        let model: String
        let twoToolThreshold: Value
        let threeToolThreshold: Value
        let debugOrderThreshold: Value
        let table: [String: [Row]]
        let threeToolTable: [String: [Row]]
    }
    private struct Table: Decodable { let knowledge: Knowledge }
    private struct Phrase: Decodable { let text: String; let expect: String }

    private func load() throws -> Knowledge {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "call-calibration", withExtension: "json"), "call-calibration.json is missing from the test bundle")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: file)).knowledge
    }

    private let memory = ToolSpec(name: "search_memory", description: "", schema: .none)
    private let knowledge = ToolSpec(name: "knowledge_search", description: "", schema: .none)
    private let look = ToolSpec(name: "look", description: "", schema: .none)

    /// Rows that should call (`knowledge` and `memory` phrases) and rows that should not (`none`), at or above a value.
    private func shares(_ rows: [Row], at th: Double) -> (calls: Int, positives: Int, falseCalls: Int, nones: Int) {
        let pos = rows.filter { $0.expect != "none" }, neg = rows.filter { $0.expect == "none" }
        return (pos.filter { $0.p >= th }.count, pos.count, neg.filter { $0.p >= th }.count, neg.count)
    }

    /// The rule: on core and calibration, the value (steps of 0.01) with the largest gap between the share of `knowledge` and `memory` phrases that
    /// call and the share of `none` phrases that call; ties go to the higher value. The held-out phrases are never used to choose.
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

    func testThePhrasesAndTheTableHaveTheMemorySetsShape() throws {
        let t = try load()
        XCTAssertEqual(t.model, "volocal-v5")
        XCTAssertEqual(Set(t.table.keys), ["two-tools", "three-tools"])
        XCTAssertEqual(Set(t.threeToolTable.keys), ["three-memory", "three-look", "debug-order", "debug-memory", "debug-look"])
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "knowledge-phrases", withExtension: "json"), "knowledge-phrases.json is missing from the test bundle")
        let phrases = try JSONDecoder().decode([String: [Phrase]].self, from: Data(contentsOf: file))
        XCTAssertEqual(phrases.mapValues(\.count), ["core": 12, "calibration": 42, "heldout": 36])
        XCTAssertTrue(phrases.values.joined().allSatisfy { ["knowledge", "memory", "none"].contains($0.expect) })
        let memoryFile = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "memory-phrases", withExtension: "json"))
        let memoryPhrases = try JSONDecoder().decode([String: [Phrase]].self, from: Data(contentsOf: memoryFile))
        for (g, rows) in phrases {
            for r in rows where r.expect == "memory" { XCTAssertTrue(memoryPhrases[g]?.contains { $0.text == r.text && $0.expect == "memory" } == true, "memory row taken from memory-phrases.json: \(r.text)") }
            XCTAssertTrue(rows.contains { $0.expect == "knowledge" } && rows.contains { $0.expect == "memory" } && rows.contains { $0.expect == "none" }, g)
        }
        for (name, rows) in t.table {
            XCTAssertTrue(rows.allSatisfy { $0.set == name }, name)
            XCTAssertEqual(rows.count, 90, name)
            XCTAssertEqual(rows.map { "\($0.group)|\($0.expect)|\($0.text)" }, ["core", "calibration", "heldout"].flatMap { g in (phrases[g] ?? []).map { "\(g)|\($0.expect)|\($0.text)" } }, "\(name) holds the phrases of knowledge-phrases.json, in order")
        }
    }

    func testTheConstantIsTheValueTheRuleGivesOnTheCommittedTable() throws {
        let t = try load()
        let rows = try XCTUnwrap(t.table["two-tools"])
        XCTAssertEqual(NativeToolCalling.knowledgeOfferThreshold, fitted(rows), "the rule's value on core and calibration")
        XCTAssertEqual(t.twoToolThreshold.value, NativeToolCalling.knowledgeOfferThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge]), NativeToolCalling.knowledgeOfferThreshold)
        // The counts written in the doc comment of the constant.
        let s = shares(rows, at: NativeToolCalling.knowledgeOfferThreshold)
        XCTAssertEqual(s.positives, 51); XCTAssertEqual(s.calls, 49); XCTAssertEqual(s.nones, 39); XCTAssertEqual(s.falseCalls, 0)
        let f = shares(rows.filter { $0.group != "heldout" }, at: NativeToolCalling.knowledgeOfferThreshold)
        XCTAssertEqual(f.calls, 30); XCTAssertEqual(f.positives, 31); XCTAssertEqual(f.falseCalls, 0); XCTAssertEqual(f.nones, 23)
    }

    /// The union of the three phrase files at one offer: should-call rows are the look, memory and knowledge phrases, unrelated rows the `none` phrases.
    func testTheThreeToolOffersHaveTheValueTheRuleGivesOnTheUnionOfTheThreeFiles() throws {
        let t = try load()
        let three = try XCTUnwrap(t.table["three-tools"]) + XCTUnwrap(t.threeToolTable["three-memory"]) + XCTUnwrap(t.threeToolTable["three-look"])
        let debug = try XCTUnwrap(t.threeToolTable["debug-order"]) + XCTUnwrap(t.threeToolTable["debug-memory"]) + XCTUnwrap(t.threeToolTable["debug-look"])
        XCTAssertEqual(fitted(three), NativeToolCalling.threeToolOfferThreshold)
        XCTAssertEqual(fitted(debug), NativeToolCalling.debugOrderOfferThreshold)
        XCTAssertEqual(t.threeToolThreshold.value, NativeToolCalling.threeToolOfferThreshold)
        XCTAssertEqual(t.debugOrderThreshold.value, NativeToolCalling.debugOrderOfferThreshold)
        // The counts written in the doc comments, on core and calibration.
        let a = shares(three.filter { $0.group != "heldout" }, at: NativeToolCalling.threeToolOfferThreshold)
        XCTAssertEqual(a.calls, 77); XCTAssertEqual(a.positives, 79); XCTAssertEqual(a.falseCalls, 12); XCTAssertEqual(a.nones, 83)
        let b = shares(debug.filter { $0.group != "heldout" }, at: NativeToolCalling.debugOrderOfferThreshold)
        XCTAssertEqual(b.calls, 78); XCTAssertEqual(b.positives, 79); XCTAssertEqual(b.falseCalls, 13); XCTAssertEqual(b.nones, 83)
    }

    func testTheThresholdFollowsTheOfferedTools() {
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory]), NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory, knowledge]), 0.96)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge, look]), 0.93, "the Debug order has its own value")
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge]), 0.94)
        XCTAssertEqual(NativeToolCalling.threshold(for: [knowledge, memory]), NativeToolCalling.openerThreshold, "only the exact offer has the value")
        XCTAssertEqual(NativeToolCalling.threshold(for: [knowledge]), NativeToolCalling.openerThreshold)
    }
}
