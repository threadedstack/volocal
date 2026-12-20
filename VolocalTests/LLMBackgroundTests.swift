import XCTest
import UIKit
@testable import Volocal

/// G1 #9: backgrounding mid-decode. The OS can deliver didEnterBackground WITHOUT willResignActive; the decode
/// must be aborted anyway, and a context whose decode failed (GPU access revoked) must be rebuilt.
@MainActor
final class LLMBackgroundTests: XCTestCase {
    func testCancelStateRecordsDecodeFailure() {
        let st = LlamaCancelState()
        XCTAssertFalse(st.hasFailed)
        st.markFailed()
        XCTAssertTrue(st.hasFailed)
        st.abort(); st.rearm(); st.suspend(); st.resume()
        XCTAssertTrue(st.hasFailed, "only a rebuilt context clears the failure")
    }

    func testBackgroundWithoutResignAbortsAndForegroundRestores() {
        let llm = LocalLlamaProvider()
        XCTAssertFalse(llm.isInactive)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(llm.isInactive, "background alone must abort GPU work")
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertFalse(llm.isInactive)
        // resign THEN background
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(llm.isInactive)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    func testFailedContextIsRebuiltAndGeneratesAgain() async throws {
        let path = try XCTUnwrap(ModelRegistry.llmModelPath, "model missing from the app container")
        let llm = LocalLlamaProvider()
        try await llm.loadModel(path: path, contextSize: 1024)
        llm.maxTokens = 16
        var first = ""
        for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Say hi.")]) { first += t }
        XCTAssertFalse(first.isEmpty)
        let before = llm.context
        // What a decode submitted in the background does to the context.
        llm.context?.cancelState.markFailed()
        var second = ""
        for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Say hello.")]) { second += t }
        XCTAssertEqual(llm.rebuildCount, 1)
        XCTAssertFalse(second.isEmpty, "the turn after the failure must generate on the rebuilt context")
        XCTAssertFalse(llm.context === before)
        XCTAssertEqual(llm.context?.cancelState.hasFailed, false)
        XCTAssertNil(llm.error)
    }
}
