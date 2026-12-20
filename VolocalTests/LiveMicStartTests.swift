import XCTest
@testable import Volocal

/// G1 #31: the pipeline must never claim `.listening` while the mic is not feeding the ASR.
@MainActor
final class LiveMicStartTests: XCTestCase {
    func testStartListeningFailsBeforeModelsLoaded() {
        let stt = STTManager()
        stt.sharedAudio = SharedAudioEngine()
        XCTAssertFalse(stt.startListening())
        XCTAssertFalse(stt.isListening)
        XCTAssertEqual(stt.error, "STT not initialized")
    }

    func testStartListeningFailsWithoutAudioEngine() {
        let stt = STTManager()
        XCTAssertFalse(stt.startListening())
        XCTAssertFalse(stt.isListening)
    }
}
