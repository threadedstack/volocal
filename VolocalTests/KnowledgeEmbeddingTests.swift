import SQLite3
import XCTest
@testable import Volocal

/// Runs ON the iPhone against the real search model (no `target: sim` tag): the phone's embedding of a passage's stored text is closest to the vector
/// the pack builder stored for that passage, among every passage of the fixture pack.
@MainActor
final class KnowledgeEmbeddingTests: XCTestCase {
    func testThePhonesEmbeddingOfStoredTextIsClosestToThePassagesOwnVector() async throws {
        try await EmbedderModel.shared.load()
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "knowledge-fixture", withExtension: "vkp"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var s: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT id, text, vector FROM passages ORDER BY id", -1, &s, nil), SQLITE_OK)
        defer { sqlite3_finalize(s) }
        var texts: [Int: String] = [:]
        var vectors: [Int: [Float]] = [:]
        while sqlite3_step(s) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(s, 0))
            texts[id] = String(cString: sqlite3_column_text(s, 1))
            let n = Int(sqlite3_column_bytes(s, 2)) / 4
            vectors[id] = Array(UnsafeBufferPointer(start: sqlite3_column_blob(s, 2).assumingMemoryBound(to: Float.self), count: n))
        }
        XCTAssertEqual(vectors.count, 865)
        func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }
        for id in [7, 27, 150, 337, 701] {
            let v = try await MemoryEmbedder.shared.embedPassage(try XCTUnwrap(texts[id]))
            XCTAssertEqual(v.count, EmbedderModel.dims)
            let best = vectors.max { dot($0.value, v) < dot($1.value, v) }
            XCTAssertEqual(best?.key, id, "passage \(id)")
            XCTAssertGreaterThan(dot(vectors[id]!, v), 0.97, "passage \(id)")
        }
    }
}
