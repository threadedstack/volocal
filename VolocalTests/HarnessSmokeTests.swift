import XCTest
@testable import Volocal

final class HarnessSmokeTests: XCTestCase {
    func testLoggingSubsystem() {
        XCTAssertEqual(VLog.subsystem, "com.threadedstack.volocal")
    }

    func testSentenceBufferEmitsSentence() {
        let buffer = SentenceBuffer()
        var sentences: [String] = []
        buffer.onSentenceReady = { sentences.append($0) }
        buffer.append("Hello there friend. How")
        buffer.flush()
        XCTAssertFalse(sentences.isEmpty)
        XCTAssertTrue(sentences.joined(separator: " ").contains("Hello there friend"))
    }
}
