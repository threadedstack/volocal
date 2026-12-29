import UIKit
import XCTest
@testable import Volocal

/// The term-kind rule counts word pieces with the embedding model's own vocabulary (context plan 4.10). Runs ON the iPhone against the downloaded
/// search model (a required model, downloaded with the others): the app's counts must equal the fitting script's (`llama-tokenize --no-bos --no-parse-special`)
/// for every term of the committed calibration queries.
@MainActor
final class WordPieceTests: XCTestCase {
    func testTheAppCountsWordPiecesAsTheFittingScriptDoes() async throws {
        try await EmbedderModel.shared.load()   // a required model: on the phone with the others
        let embedder = MemoryEmbedder.shared
        let url = try XCTUnwrap(Bundle(for: WordPieceTests.self).url(forResource: "recall-wordpieces", withExtension: "json"))
        struct Counts: Decodable { let embedder: String; let counts: [String: Int] }
        let expected = try JSONDecoder().decode(Counts.self, from: Data(contentsOf: url))
        XCTAssertEqual(expected.embedder, EmbedderModel.modelID)
        let words = expected.counts.keys.sorted()
        let got = await embedder.wordPieces(words)
        // The same through the protocol, as the app's recall calls it: no default can answer in its place.
        let asProtocol: QueryEmbedding = embedder
        let viaProtocol = await asProtocol.wordPieces(words)
        XCTAssertEqual(viaProtocol, got, "the protocol path gives the same pieces")
        var differing: [String] = []
        for (w, n) in zip(words, got) where expected.counts[w] != n { differing.append("\(w): app \(n), script \(expected.counts[w] ?? -1)") }
        XCTAssertTrue(differing.isEmpty, "word-piece counts that differ: \(differing)")
        XCTAssertGreaterThan(words.count, 100)
        XCTAssertTrue(expected.counts.values.contains { $0 > 1 } && expected.counts.values.contains { $0 == 1 })
    }

    /// The search model is loaded once and never freed: a memory warning and the app going to the background leave it loaded and answering, and a second
    /// load finds it loaded.
    func testTheSearchModelStaysLoaded() async throws {
        try await EmbedderModel.shared.load()
        let embedder = MemoryEmbedder.shared
        let loadMs = await embedder.loadMs
        let before = try await embedder.embedQuery("where does my sister live")
        let nc = NotificationCenter.default
        nc.post(name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)
        nc.post(name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(EmbedderModel.shared.isLoaded)
        let loadedAfter = await embedder.isLoaded
        XCTAssertTrue(loadedAfter)
        let loadMsAfter = await embedder.loadMs
        XCTAssertEqual(loadMsAfter, loadMs, "not freed, so not loaded again")
        let after = try await embedder.embedQuery("where does my sister live")
        XCTAssertEqual(after, before)
        try await EmbedderModel.shared.load()
        let loadMsSecond = await embedder.loadMs
        XCTAssertEqual(loadMsSecond, loadMs, "a second load finds it loaded")
    }
}
