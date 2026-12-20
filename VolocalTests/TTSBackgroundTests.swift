import XCTest
@testable import Volocal

/// G1 #8: backgrounding mid-speech must abort TTS quietly (no "speak failed"), and real failures still surface.
@MainActor
final class TTSBackgroundTests: XCTestCase {
    func testSpeakWhileInactiveIsSuppressedNotAFailure() async {
        let tts = TTSManager()
        tts.willResignActive()
        await tts.speak("Hello there, this should not synthesize.")
        XCTAssertNil(tts.error)
        XCTAssertEqual(tts.failureCount, 0)
        XCTAssertEqual(tts.suppressedCount, 1)
        XCTAssertFalse(tts.isSpeaking)
        tts.didBecomeActive()
    }

    func testRealFailureStillSurfacesWhenActive() async {
        let tts = TTSManager()   // no engine loaded: a genuine failure
        await tts.speak("Hello there.")
        XCTAssertEqual(tts.failureCount, 1)
        XCTAssertNotNil(tts.error)
    }

    func testResignWhileSpeakingFiresInterruptedAndStops() {
        let tts = TTSManager()
        var fired = 0
        tts.onInterrupted = { fired += 1 }
        tts.isSpeaking = true
        tts.willResignActive()
        XCTAssertEqual(fired, 1)
        XCTAssertFalse(tts.isSpeaking)
        XCTAssertTrue(tts.isInactive)
        tts.didBecomeActive()
        tts.willResignActive()          // not speaking now: no interrupt
        XCTAssertEqual(fired, 1)
        tts.didBecomeActive()
        XCTAssertFalse(tts.isInactive)
    }

    func testCancelledSynthesisAfterResignIsNotCountedAsFailure() async {
        let tts = TTSManager()
        let speak = Task { await tts.speak("Hello there.") }   // fails with engineNotLoaded...
        tts.willResignActive()                                  // ...but we are inactive by the time it reports
        await speak.value
        XCTAssertNil(tts.error)
        XCTAssertEqual(tts.failureCount, 0)
        tts.didBecomeActive()
    }
}

@MainActor
final class TTSBackgroundEnterTests: XCTestCase {
    func testEnterBackgroundWithoutResignBlocksAndForegroundRestores() async {
        let tts = TTSManager()
        var fired = 0
        tts.onInterrupted = { fired += 1 }
        tts.isSpeaking = true
        tts.didEnterBackground()
        XCTAssertTrue(tts.isInactive)
        XCTAssertEqual(fired, 1)
        tts.didEnterBackground()              // already inactive: no second resign
        XCTAssertEqual(tts.resignCount, 1)
        await tts.speak("Hello there.")
        XCTAssertEqual(tts.failureCount, 0)
        tts.didBecomeActive()                 // also what willEnterForeground calls
        XCTAssertFalse(tts.isInactive)
    }
}
