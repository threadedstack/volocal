import XCTest
@testable import Volocal

// target: sim (arithmetic over the committed calibration table: no model, audio or performance dependency)
final class MemoryCallThresholdTests: XCTestCase {
    private struct Row: Decodable { let set: String; let expect: String; let p: Double }
    private struct Table: Decodable { let table: [String: [Row]] }

    private func rows() throws -> [Row] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/ai/evidence/T04/call-calibration.json")
        return try XCTUnwrap(JSONDecoder().decode(Table.self, from: Data(contentsOf: file)).table["memory"])
    }

    private func share(_ rows: [Row], _ expect: String, _ threshold: Double) -> Double {
        let s = rows.filter { $0.expect == expect }
        return Double(s.filter { $0.p >= threshold }.count) / Double(s.count)
    }

    /// The value that maximises (share of memory questions that call) - (share of unrelated phrases that call) on core + calibration; ties to the higher value.
    private func derived(_ rows: [Row]) -> Double {
        var best: (j: Double, th: Double)?
        for th in Set(rows.map(\.p)).sorted() {
            let j = share(rows, "memory", th) - share(rows, "none", th)
            if best == nil || j > best!.j || (j == best!.j && th > best!.th) { best = (j, th) }
        }
        return best!.th
    }

    func testTheConstantIsTheValueTheCommittedTableGives() throws {
        let all = try rows()
        let calibration = all.filter { $0.set != "heldout" }
        XCTAssertEqual(calibration.filter { $0.expect == "memory" }.count, 24)
        XCTAssertEqual(calibration.filter { $0.expect == "none" }.count, 30)
        XCTAssertEqual(derived(calibration), NativeToolCalling.memoryOnlyThreshold, "the constant drifted from the measured table: recompute it and the comment, plan 4.11 and the spec")
        // The shares stated beside the constant.
        let th = NativeToolCalling.memoryOnlyThreshold
        XCTAssertEqual(calibration.filter { $0.expect == "memory" && $0.p >= th }.count, 22)
        XCTAssertEqual(calibration.filter { $0.expect == "none" && $0.p >= th }.count, 7)
        let held = all.filter { $0.set == "heldout" }
        XCTAssertEqual(held.filter { $0.expect == "memory" && $0.p >= th }.count, 16)
        XCTAssertEqual(held.filter { $0.expect == "none" && $0.p >= th }.count, 4)
    }

    func testTheThresholdFollowsTheOfferedTools() throws {
        let memory = ToolSpec(name: "search_memory", description: "", schema: .none)
        let look = ToolSpec(name: "look", description: "", schema: .none)
        let other = ToolSpec(name: "echo_args", description: "", schema: .none)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory]), NativeToolCalling.memoryOnlyThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look]), NativeToolCalling.openerThreshold)
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), 0.35, "look decides: V04d's value, unchanged")
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, look]), 0.35)
        XCTAssertEqual(NativeToolCalling.threshold(for: [memory, other]), 0.35, "a set that was not measured keeps V04d's value")
        XCTAssertEqual(NativeToolCalling.threshold(for: []), 0.35)
        // The T04 check's question: 0.3246 with the memory tool alone calls now; with look also on offer it already did.
        XCTAssertTrue(NativeToolCalling.isCall(p: 0.3245542049407959, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [memory])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.3245542049407959, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:", threshold: NativeToolCalling.threshold(for: [look])))
        XCTAssertFalse(NativeToolCalling.isCall(p: 0.3245542049407959, piece: "<tool_call>", opener: "<tool_call>", stub: "[mood:"), "no threshold given: V04d's")
    }
}
