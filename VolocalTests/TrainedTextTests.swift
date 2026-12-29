import XCTest
@testable import Volocal

// target: sim
/// The text and limits the model is trained on: the `look` tool as the model reads it, its result, the frames' size and the call limits.
final class TrainedTextTests: XCTestCase {
    func testLookToolIsTheTrainedDefinitionOnTheDeviceAndOnAServer() {
        let expected = #"{"type":"function","function":{"name":"look","description":"Look through the phone camera at what is in front of the user right now, and read any text there. Call it when the user asks what you see, asks you to look at, read aloud, describe or identify something, or asks about something they hold, show or point at. Do not call it for facts, searches, or sayings like see you later.","parameters":{"type":"object","properties":{},"required":[]}}}"#
        XCTAssertEqual(OpenAIToolFormat.json(LookTool().spec.forLocal.openAIFunction), expected)
        let sent = RemoteOpenAIProvider.encode(["model": "m"], tools: [LookTool().spec.forLocal.openAIFunction]).flatMap { String(data: $0, encoding: .utf8) }
        XCTAssertTrue(sent?.contains(#""tools":["# + expected + "]") == true, "a server is sent the same definition: \(sent ?? "")")
    }

    func testLookResultIsOnePictureAtFiveHundredTwelveThenTheNote() {
        XCTAssertEqual(VisionImageSize.request, 512)
        XCTAssertEqual(VisionImageSize.frame, 256)
        XCTAssertEqual(LookToolText.resultNote, "Here is the picture the camera just took. Answer the user from it; the picture is the result, so do not call the tool again.")
        let img = VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]))
        let tool = ChatMessage(role: .tool, content: LookToolText.resultNote, images: [img], toolCallID: "c1")
        let text = ChatTemplates.renderable(tool).content
        XCTAssertEqual(text, MediaMarker.prefix(forImages: 1) + LookToolText.resultNote, "the picture, then the note")
    }

    func testCallLimitsAndToolOrder() {
        XCTAssertEqual(Qwen35ToolFormat().maxParallelCalls, 4)
        XCTAssertEqual(ToolLoop.maxRounds, 3)
        let look = LookTool().spec, memory = ToolSpec(name: "search_memory", description: "d", schema: .none)
        XCTAssertEqual(PromptComposer.suffix("Begin every reply with x", tools: [look, memory]), PromptComposer.suffix("Begin every reply with x", tools: [memory, look]))
        XCTAssertEqual(NativeToolCalling.threshold(for: [look, memory]), NativeToolCalling.threshold(for: [memory, look]))
    }

    func testRepliesStopAtOneHundredSixtyTokensWithTheTrainedRepeatPenalty() {
        XCTAssertEqual(SamplingParams.voiceDefault.maxTokens, 160)
        XCTAssertEqual(SamplingParams.voiceDefault.temperature, 0.7)
        XCTAssertEqual(SamplingParams.voiceDefault.penaltyRepeat, 1.0)
    }
}
