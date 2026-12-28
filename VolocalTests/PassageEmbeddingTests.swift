import XCTest
@testable import Volocal

/// The passage call of the shared search model (knowledge search plan, K01). Runs ON the iPhone against the real model.
@MainActor
final class PassageEmbeddingTests: XCTestCase {
    func testThePassageCallEmbedsStoredTextAndAnswersWhileIdleWorkIsStopped() async throws {
        try await EmbedderModel.shared.load()
        let e = MemoryEmbedder.shared
        let text = "Mount Everest is Earth's highest mountain above sea level, located in the Himalayas on the border between Nepal and China."
        let stored = try await e.embed(text, query: false)
        let passage = try await e.embedPassage(text)
        XCTAssertEqual(passage, stored, "the vector of the text as stored text: no query prefix")
        let asQuery = try await e.embedQuery(text)
        XCTAssertNotEqual(passage, asQuery, "the query call adds the search prefix")

        // Idle work is stopped: the stored-text call stops, the passage call answers.
        let run = e.abort.beginRun()
        e.abort.stop(run: run)
        defer { e.abort.endRun(run) }
        do { _ = try await e.embed(text, query: false); XCTFail("a stored text gives way to a stop of idle work") }
        catch { XCTAssertEqual("\(error)", "\(EmbedderError.stopped)") }
        let during = try await e.embedPassage(text)
        XCTAssertEqual(during, stored)
        XCTAssertTrue(e.abort.requested, "the stop stayed in force while the passage was embedded")
    }
}
