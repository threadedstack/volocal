// target: sim
import XCTest
@testable import Volocal

final class SSEParserTests: XCTestCase {
    private let body = "data: {\"a\":1}\r\n\r\n: keepalive\n\ndata: line1\ndata: line2\n\ndata:no-space\r\rdata: [DONE]\n\n"

    func testEventsSurviveEveryChunkBoundaryAndLineEnding() {
        let expected = ["{\"a\":1}", "line1\nline2", "no-space", "[DONE]"]
        let bytes = Array(body.utf8)
        for size in [1, 2, 3, 5, 7, 64, Int.max] {
            XCTAssertEqual(SSEParser.parse(bytes, chunking: [size]).map(\.data), expected, "chunk size \(size)")
        }
        XCTAssertEqual(SSEParser.parse(bytes, chunking: [1, 4, 2]).map(\.data), expected)
    }

    func testMultiByteCharacterSplitAcrossChunks() {
        let bytes = Array("data: héllo 😀\n\n".utf8)
        XCTAssertEqual(SSEParser.parse(bytes, chunking: [1]).map(\.data), ["héllo 😀"])
    }

    func testTrailingPartialLineAndUnterminatedEventAreFlushed() {
        XCTAssertEqual(SSEParser.parse(Array("data: [DONE]".utf8)).map(\.data), ["[DONE]"])
        XCTAssertEqual(SSEParser.parse(Array("data: x\n".utf8)).map(\.data), ["x"])
    }
}
