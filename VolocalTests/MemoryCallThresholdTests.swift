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
        XCTAssertEqual(t.model, "volocal-v3")
        XCTAssertEqual(t.calibratedThreshold.value, NativeToolCalling.calibratedThreshold)
        XCTAssertEqual(t.memoryOnlyThreshold.value, NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.calibratedThreshold, 0.40)
        XCTAssertEqual(NativeToolCalling.memoryOnlyThreshold, 0.40)
        XCTAssertEqual(Set(t.table.keys), ["both-memory", "both-look", "memory", "camera"])
        for (name, rows) in t.table { XCTAssertTrue(rows.allSatisfy { $0.set == name }, name) }
        let th = NativeToolCalling.memoryOnlyThreshold
        // Every row that should call does: memory questions with both tools and with the memory tool alone, look phrases with both.
        for (name, expect) in [("both-memory", "memory"), ("memory", "memory"), ("both-look", "look")] {
            let c = count(try XCTUnwrap(t.table[name]), expect, atOrAbove: th)
            XCTAssertEqual(c.n, 42, name)
            XCTAssertEqual(c.calls, 42, "\(name): every \(expect) row calls")
        }
        // Unrelated phrases at or above the threshold, per set.
        for (name, calls) in [("both-memory", 1), ("both-look", 1), ("memory", 1), ("camera", 2)] {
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
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), 0.40, "look and memory together")
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, look]), 0.40)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, other]), 0.40, "a set that was not measured keeps the default value")
        XCTAssertEqual(NativeToolCalling.threshold(for: []), 0.40)
        XCTAssertTrue(NativeToolCalling.isCall(p: 0.40, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [memory])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.3999, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [memory])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.3999, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:"), "no threshold given: the default one")
    }
}
