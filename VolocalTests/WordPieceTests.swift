import XCTest
@testable import Volocal

/// The term-kind rule counts word pieces with the embedding model's own vocabulary (context plan 4.10). Runs ON the iPhone against the downloaded
/// search model (`validation/t03.sh` downloads it): the app's counts must equal the fitting script's (`llama-tokenize --no-bos --no-parse-special`)
/// for every term of the committed calibration queries.
@MainActor
final class WordPieceTests: XCTestCase {
    func testTheAppCountsWordPiecesAsTheFittingScriptDoes() async throws {
        EmbedderModel.shared.refresh()
        let path = try XCTUnwrap(EmbedderModel.shared.path, "the search model is not on the phone (run validation/t03.sh first)")
        let embedder = MemoryEmbedder.shared
        try await embedder.load(path: path)
        defer { Task { await embedder.free() } }
        let url = try XCTUnwrap(Bundle(for: WordPieceTests.self).url(forResource: "recall-wordpieces", withExtension: "json"))
        struct Counts: Decodable { let embedder: String; let counts: [String: Int] }
        let expected = try JSONDecoder().decode(Counts.self, from: Data(contentsOf: url))
        XCTAssertEqual(expected.embedder, EmbedderModel.modelID)
        let words = expected.counts.keys.sorted()
        let pieces = await embedder.wordPieces(words)
        let got = try XCTUnwrap(pieces)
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
}
