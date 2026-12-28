import XCTest
@testable import Volocal

// target: sim
/// The Swift splitter gives the passages the pack builder gives: every case of the shared fixture.
final class PassageSplitterTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Case: Decodable { let name: String; let text: String; let passages: [String] }
        let minWords: Int, maxWords: Int, cases: [Case]
    }

    func testEveryCaseOfTheSharedFixture() throws {
        let url = try XCTUnwrap(Bundle(for: PassageSplitterTests.self).url(forResource: "passage-fixture", withExtension: "json"))
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(f.minWords, PassageSplitter.minWords)
        XCTAssertEqual(f.maxWords, PassageSplitter.maxWords)
        XCTAssertGreaterThan(f.cases.count, 20)
        for c in f.cases { XCTAssertEqual(PassageSplitter.passages(c.text), c.passages, c.name) }
    }
}
