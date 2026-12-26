// target: sim
import XCTest
@testable import Volocal

final class LlamaLogTests: XCTestCase {
    func testErrorAndContinuationLinesReachTheAppLogAndInfoDoesNot() {
        var out: [(Int32, String)] = []
        let sink = LlamaLog.Sink { out.append(($0, $1)) }
        sink.feed(level: 2, text: "ggml_metal_init: allocating ")
        sink.feed(level: 5, text: "more of the info line\n")
        sink.feed(level: 4, text: "ggml_metal_synchronize: error: command buffer 3 failed with status 4\n")
        sink.feed(level: 5, text: "error: Insufficient Memory ")
        sink.feed(level: 5, text: "(00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)\n")
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].0, 4)
        XCTAssertTrue(out[0].1.contains("command buffer 3 failed"))
        XCTAssertEqual(out[1].1, "error: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)")
    }
}
