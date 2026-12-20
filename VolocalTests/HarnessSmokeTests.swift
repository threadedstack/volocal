import XCTest
@testable import Volocal

// target: sim (no model, audio, thermal, lock or performance dependency)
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
