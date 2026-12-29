import XCTest
@testable import Volocal

/// P01 (hostile persona acceptance): the mood parser is in the live pipeline path. Tags never reach the visible
/// reply, the spoken sentences or the TTS input; a missing/garbled tag falls back to neutral so the face keeps a
/// mood; the prompt history keeps the reply as the model wrote it, tags included.
@MainActor
final class MoodWiringTests: XCTestCase {
    private func run(_ script: [String]) async throws -> (pipeline: VoicePipeline, spoken: [String]) {
        let pipeline = VoicePipeline()
        pipeline.llmManager.backendOverride = ScriptedBackend(script: script)
        var spoken: [String] = []
        pipeline.segmentObserver = { spoken.append($0) }
        pipeline.debugInjectUtterance("hello")
        let deadline = Date().addingTimeInterval(20)
        try await Task.sleep(for: .milliseconds(200))
        while Date() < deadline, pipeline.conversationHistory.count < 2 || !(pipeline.state == .listening || pipeline.state == .idle) { try await Task.sleep(for: .milliseconds(50)) }
        pipeline.segmentObserver = nil
        pipeline.llmManager.backendOverride = nil
        return (pipeline, spoken)
    }

    func testTagIsStrippedLoggedAndKeptRawForThePrompt() async throws {
        let (p, spoken) = try await run(["tok:[mo", "tok:od:happy:3]", "tok:Great news. ", "tok:[mood:sad]", "tok:Oh no."])
        XCTAssertEqual(spoken, ["Great news.", "Oh no."])
        XCTAssertEqual(p.conversationHistory.last?.text, "Great news. Oh no.")
        XCTAssertEqual(p.moodLog, ["happy@3 seg=0", "sad@2 seg=1"])
        XCTAssertEqual(p.currentMood?.mood, .sad)
        XCTAssertEqual(p.conversationHistory.last?.rawText, "[mood:happy:3]Great news. [mood:sad]Oh no.")
        // The model is shown its own reply as it wrote it, tags included; the UI never sees them.
        let sent = p.conversationHistory.chatMessages.last
        XCTAssertTrue(sent?.content.hasPrefix("[mood:happy:3]") ?? false)
        XCTAssertFalse(spoken.joined().contains("["))
    }

    func testReplyIsKeptAsWrittenForThePrompt() async throws {
        let (p, _) = try await run(["tok:[mood:proud] ", "tok:I did it. ", "tok:[mood:happy:1] ", "tok:Yes."])
        XCTAssertEqual(p.conversationHistory.last?.rawText, "[mood:proud] I did it. [mood:happy:1] Yes.")
        XCTAssertEqual(p.conversationHistory.chatMessages.last?.content, "[mood:proud] I did it. [mood:happy:1] Yes.")
    }

    func testRealModelStyleLeadingBracketsAreMoodTags() async throws {
        for lead in ["[neutral attentive thinking] ", "[neutral curious] ", "[happy: delighted] "] {
            let (p, spoken) = try await run(["tok:" + lead, "tok:All good."])
            XCTAssertEqual(spoken, ["All good."], lead)
            XCTAssertEqual(p.conversationHistory.last?.text, "All good.", lead)
            XCTAssertEqual(p.moodEventCount, 1, lead)
        }
    }

    func testOrdinaryBracketsLaterInTheReplyAreNotSwallowed() async throws {
        let (p, _) = try await run(["tok:Sure. See [the manual] for details."])
        XCTAssertEqual(p.conversationHistory.last?.text, "Sure. See [the manual] for details.")
    }

    func testMissingTagFallsBackToNeutralWithTextIntact() async throws {
        let (p, spoken) = try await run(["tok:Arr, matey. ", "tok:Fair winds."])
        XCTAssertEqual(spoken, ["Arr, matey.", "Fair winds."])
        XCTAssertEqual(p.moodLog, ["neutral@2 seg=0"])
        XCTAssertEqual(p.currentMood?.mood, .neutral)
    }

    func testMalformedBracketTextIsNeverSpoken() async throws {
        let (p, spoken) = try await run(["tok:[neutral: attentive] ", "tok:Hello there."])
        XCTAssertEqual(spoken, ["Hello there."], "spoken: \(spoken)")
        XCTAssertEqual(p.conversationHistory.last?.text, "Hello there.")
        XCTAssertEqual(p.moodLog, ["neutral@2 seg=0"], "the leading [neutral: attentive] is the mood tag")
    }
}
