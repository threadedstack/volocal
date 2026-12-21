import XCTest
@testable import Volocal

// target: sim
/// X03: the pipeline records the ordered phase/turn-end events the barge-in validation asserts on the device
/// (`speaking` -> `end:interrupted:<cause>` -> `listening`), the turn-end event landing before the tracker's own `listening`.
@MainActor
final class PhaseTraceTests: XCTestCase {
    func testInterruptDuringSpeechTracesSpeakingEndInterruptedListening() async throws {
        let sp = FakeSpeaker(); sp.firstFrameDelayMs = 50
        let p = VoicePipeline()
        p.speechOverride = sp
        let backend = ScriptedBackend(script: ["tok:Here is a long story. ", "tok:It goes on and on. ", "tok:And on again. "])
        backend.delayMs = 150
        p.llmManager.backendOverride = backend
        p.debugInjectUtterance("tell me a story")
        let end = Date().addingTimeInterval(10)
        while Date() < end, p.state != .speaking { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(p.state, .speaking)
        p.resetChat()
        try await Task.sleep(for: .milliseconds(300))
        let labels = p.phaseTrace.map(\.label)
        let i = try XCTUnwrap(labels.lastIndex(of: "speaking"), "\(labels)")
        XCTAssertEqual(Array(labels[i...].prefix(3)), ["speaking", "end:interrupted:user", "listening"], "\(labels)")
        XCTAssertLessThanOrEqual(p.phaseTrace[i].ms, p.phaseTrace[i + 1].ms)
    }

    func testTraceIsCapped() {
        let p = VoicePipeline()
        for n in 0..<350 { p.notePhase("e\(n)") }
        XCTAssertEqual(p.phaseTrace.count, 200)
        XCTAssertEqual(p.phaseTrace.last?.label, "e349")
    }
}
