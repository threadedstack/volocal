import XCTest
@testable import Volocal

// target: sim (counts over the committed calibration table: no model, audio or performance dependency)
final class MemoryCallThresholdTests: XCTestCase {
    private struct Row: Decodable { let set: String; let expect: String; let p: Double; let text: String }
    private struct Value: Decodable { let value: Double }
    private struct Table: Decodable {
        let model: String
        let calibratedThreshold: Value
        let memoryOnlyThreshold: Value
        let table: [String: [Row]]
    }

    private func load() throws -> Table {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "call-calibration", withExtension: "json"), "call-calibration.json is missing from the test bundle")
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: file))
    }

    private func count(_ rows: [Row], _ expect: String, atOrAbove th: Double) -> (n: Int, calls: Int) {
        let s = rows.filter { $0.expect == expect }
        return (s.count, s.filter { $0.p >= th }.count)
    }

    func testTheConstantsAndTheCountsAreTheOnesTheCommittedTableGives() throws {
        let t = try load()
        XCTAssertEqual(t.model, "volocal-v4")
        XCTAssertEqual(t.calibratedThreshold.value, NativeToolCalling.calibratedThreshold)
        XCTAssertEqual(t.memoryOnlyThreshold.value, NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.calibratedThreshold, 0.09)
        XCTAssertEqual(NativeToolCalling.memoryOnlyThreshold, 0.15)
        XCTAssertEqual(Set(t.table.keys), ["both-memory", "both-look", "memory", "camera"])
        for (name, rows) in t.table { XCTAssertTrue(rows.allSatisfy { $0.set == name }, name) }
        // The rule on the core and calibration phrases: the value (steps of 0.01) with the largest gap between the share of calling rows
        // that call and the share of unrelated rows that call, ties to the higher value. The held-out phrases never choose.
        func fitted(_ names: [String]) throws -> Double {
            // Each set lists core (12) and calibration (42) first, then held-out (36).
            let rows = try names.flatMap { Array(try XCTUnwrap(t.table[$0]).prefix(54)) }
            var best = (gap: -Double.infinity, value: 0.0)
            for i in 1...99 {
                let v = Double(i) / 100
                let pos = rows.filter { $0.expect != "none" }, neg = rows.filter { $0.expect == "none" }
                let gap = Double(pos.filter { $0.p >= v }.count) / Double(pos.count) - Double(neg.filter { $0.p >= v }.count) / Double(neg.count)
                if gap >= best.gap - 1e-12 { best = (gap, v) }
            }
            return best.value
        }
        XCTAssertEqual(try fitted(["both-memory", "both-look"]), NativeToolCalling.calibratedThreshold)
        XCTAssertEqual(try fitted(["memory"]), NativeToolCalling.memoryOnlyThreshold)
        // Rows that should call, and unrelated rows that call, per set and its threshold (counts written in the doc comments of the constants).
        for (name, expect, th, calls) in [("both-memory", "memory", NativeToolCalling.calibratedThreshold, 41), ("both-look", "look", NativeToolCalling.calibratedThreshold, 42), ("memory", "memory", NativeToolCalling.memoryOnlyThreshold, 41)] {
            let c = count(try XCTUnwrap(t.table[name]), expect, atOrAbove: th)
            XCTAssertEqual(c.n, 42, name)
            XCTAssertEqual(c.calls, calls, "\(name): \(expect) rows that call")
        }
        for (name, th, calls) in [("both-memory", NativeToolCalling.calibratedThreshold, 1), ("both-look", NativeToolCalling.calibratedThreshold, 1), ("memory", NativeToolCalling.memoryOnlyThreshold, 2), ("camera", NativeToolCalling.memoryOnlyThreshold, 3)] {
            let c = count(try XCTUnwrap(t.table[name]), "none", atOrAbove: th)
            XCTAssertEqual(c.n, name == "camera" ? 4 : 48, name)
            XCTAssertEqual(c.calls, calls, "\(name): unrelated rows at or above \(th)")
        }
    }

    func testTheThresholdFollowsTheOfferedTools() throws {
        let memory = ToolSpec(name: "search_memory", description: "", schema: .none)
        let look = ToolSpec(name: "look", description: "", schema: .none)
        let other = ToolSpec(name: "echo_args", description: "", schema: .none)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory]), NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), 0.09, "look and memory together")
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, look]), 0.09)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, other]), 0.09, "a set that was not measured keeps the default value")
        XCTAssertEqual(NativeToolCalling.threshold(for: []), 0.09)
        XCTAssertTrue(NativeToolCalling.isCall(p: 0.15, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [memory])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.1499, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [memory])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.0899, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:"), "no threshold given: the default one")
    }
}
