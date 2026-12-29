import XCTest
@testable import Volocal

// target: sim (counts over the committed calibration table: no model, audio or performance dependency)
/// The call threshold of the offers that hold `knowledge_search` (knowledge search plan, section 2, "When the model calls it"), recomputed from the
/// table committed in `docs/ai/evidence/T04/call-calibration.json` (its `knowledge` part: `tool_decide` on the iPhone with Volocal v4 loaded).
final class KnowledgeCallThresholdTests: XCTestCase {
    private struct Row: Decodable { let set: String; let group: String; let expect: String; let p: Double; let text: String }
    private struct Value: Decodable { let value: Double }
    private struct Knowledge: Decodable {
        let model: String
        let twoToolThreshold: Value
        let table: [String: [Row]]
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
        XCTAssertEqual(t.model, "volocal-v4")
        XCTAssertEqual(Set(t.table.keys), ["two-tools", "three-tools"])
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
        // The training agent expected 0.40; the rule's value separates the phrases at least as well on core and calibration.
        let fit = rows.filter { $0.group != "heldout" }
        func gap(_ v: Double) -> Double { let s = shares(fit, at: v); return Double(s.calls) / Double(s.positives) - Double(s.falseCalls) / Double(s.nones) }
        XCTAssertGreaterThanOrEqual(gap(NativeToolCalling.knowledgeOfferThreshold), gap(0.40))
        // The counts written in the doc comment of the constant.
        let s = shares(rows, at: NativeToolCalling.knowledgeOfferThreshold)
        XCTAssertEqual(s.positives, 51); XCTAssertEqual(s.calls, 46); XCTAssertEqual(s.nones, 39); XCTAssertEqual(s.falseCalls, 2)
        XCTAssertEqual(shares(rows, at: 0.40).calls, 45); XCTAssertEqual(shares(rows, at: 0.40).falseCalls, 2)
        let f = shares(fit, at: NativeToolCalling.knowledgeOfferThreshold), f40 = shares(fit, at: 0.40)
        XCTAssertEqual(f.calls, 28); XCTAssertEqual(f.positives, 31); XCTAssertEqual(f.falseCalls, 1); XCTAssertEqual(f.nones, 23)
        XCTAssertEqual(f40.calls, 27); XCTAssertEqual(f40.falseCalls, 1)
    }

    func testTheThreeToolOfferKeepsItsValueWhenItsShareOfCallsIsNotLower() throws {
        let t = try load()
        let two = try XCTUnwrap(t.table["two-tools"]), three = try XCTUnwrap(t.table["three-tools"])
        let a = shares(two, at: NativeToolCalling.threshold(for: [memory, knowledge]))
        let b = shares(three, at: NativeToolCalling.threshold(for: [look, memory, knowledge]))
        XCTAssertGreaterThanOrEqual(Double(b.calls) / Double(b.positives), Double(a.calls) / Double(a.positives), "the share of knowledge and memory phrases that call with look on offer")
        // The counts written in the doc comment of `threshold(for:)`: 48 of 51 calling and 6 of 39 unrelated phrases at `openerThreshold`.
        let c = shares(three, at: NativeToolCalling.openerThreshold)
        XCTAssertEqual(c.calls, 48); XCTAssertEqual(c.falseCalls, 6)
    }

    func testTheThresholdFollowsTheOfferedTools() {
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory]), NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory, knowledge]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, knowledge]), 0.25)
        XCTAssertEqual(NativeToolCalling.threshold(for: [knowledge, memory]), NativeToolCalling.openerThreshold, "only the exact offer has the value")
        XCTAssertEqual(NativeToolCalling.threshold(for: [knowledge]), NativeToolCalling.openerThreshold)
    }
}
