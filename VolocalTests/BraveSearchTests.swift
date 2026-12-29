import XCTest
@testable import Volocal

// target: sim
final class BraveSearchTests: XCTestCase {
    func testRequestShape() throws {
        let r = BraveSearch.request(query: "how tall is everest?", key: "K3Y", endpoint: URL(string: "https://api.search.brave.com/res/v1/llm/context")!)
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertEqual(r.value(forHTTPHeaderField: "X-Subscription-Token"), "K3Y")
        XCTAssertEqual(r.timeoutInterval, 2)
        let c = try XCTUnwrap(URLComponents(url: XCTUnwrap(r.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(c.host, "api.search.brave.com"); XCTAssertEqual(c.path, "/res/v1/llm/context")
        let q = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q, ["q": "how tall is everest?", "context_threshold_mode": "strict", "maximum_number_of_urls": "3"])
        XCTAssertFalse(r.url!.absoluteString.contains("K3Y"), "the key travels in the header only")
    }

    func testParse() throws {
        let body = #"{"grounding":{"generic":[{"url":"https://a","title":"A","snippets":["one","two",5]},{"url":"https://b","title":"B","snippets":[]},{"title":"C"},{"title":"D","snippets":["x"]}]}}"#
        let pages = try XCTUnwrap(BraveSearch.parse(Data(body.utf8)))
        XCTAssertEqual(pages, [.init(title: "A", snippets: ["one", "two"]), .init(title: "B", snippets: []), .init(title: "C", snippets: [])])
        XCTAssertNil(BraveSearch.parse(Data("not json".utf8)))
        XCTAssertNil(BraveSearch.parse(Data(#"{"error":"x"}"#.utf8)))
        XCTAssertEqual(BraveSearch.parse(Data(#"{"grounding":{"generic":[]}}"#.utf8)), [])
    }

    func testPlainText() {
        XCTAssertEqual(PlainText.clean("<p>Hello <b>big</b> and bold</p><p>Next</p>"), "Hello big and bold\nNext")
        XCTAssertEqual(PlainText.clean("## Title\n**Bold** and *italic* and _under_ with [a link](https://x.y/z) and ![pic](u)."), "Title\nBold and italic and under with a link and pic.")
        XCTAssertEqual(PlainText.clean("- one\n* two"), "one\ntwo")
        XCTAssertEqual(PlainText.clean("1969. Armstrong walked on the Moon."), "1969. Armstrong walked on the Moon.")
        XCTAssertEqual(PlainText.clean("snake_case_name stays and 2 * 3 stays"), "snake_case_name stays and 2 * 3 stays")
    }

    func testIsData() {
        XCTAssertTrue(BraveSearch.isData(#"{"a": 1}"#))
        XCTAssertTrue(BraveSearch.isData("[1, 2]"))
        XCTAssertTrue(BraveSearch.isData("a | b | c | d | e"))
        XCTAssertFalse(BraveSearch.isData("[1] A sentence of prose."))
    }

    // MARK: shaping

    /// A passage of `n` words that holds `lead` first.
    func passage(_ lead: String, words n: Int) -> String {
        let filler = (0..<(n - lead.split(separator: " ").count)).map { "filler\($0)" }.joined(separator: " ")
        return "\(lead) \(filler)."
    }
    /// The vector of a text is picked by a marker word in it: marker `0` = [1,0], `1` = [0.8,0.6], `2` = [0,1].
    func embedding() -> BraveSearch.Embedding {
        func v(_ t: String) -> [Float] { t.contains("close") ? [1, 0] : t.contains("mid") ? [0.8, 0.6] : [0, 1] }
        return .init(query: { _ in [1, 0] }, passage: { v($0) })
    }

    func testShapingKeepsOnePassagePerPageClosestFirstAndDropsUnderTheCut() async throws {
        let pages: [BraveSearch.Page] = [
            .init(title: "Mid", snippets: [passage("everest mid", words: 30)]),
            .init(title: "Far", snippets: [passage("everest far", words: 30)]),
            .init(title: "Close", snippets: ["short one.", passage("everest close", words: 40), passage("close", words: 30)]),
            .init(title: "Fourth", snippets: [passage("everest close", words: 30)])]
        let r = try await BraveSearch.shape(pages, query: "everest height", cut: 0.76, embedding: embedding())
        XCTAssertEqual(r.map(\.title), ["Close", "Mid"], "closest first, the far one under the cut is dropped, only 3 pages are read")
        XCTAssertTrue(r[0].text.hasPrefix("everest close"))
    }

    func testPageWithNoQueryWordIsDroppedAndAnEmptyListIsNormal() async throws {
        let pages: [BraveSearch.Page] = [.init(title: "A", snippets: [passage("close nothing", words: 30)])]
        let r = try await BraveSearch.shape(pages, query: "everest height", cut: 0.76, embedding: embedding())
        XCTAssertEqual(r, [])
        let none = try await BraveSearch.shape([], query: "everest", cut: 0.76, embedding: embedding())
        XCTAssertEqual(none, [])
    }

    func testPassageLengthsDataAndMarkupAreHandled() async throws {
        let under = passage("everest close", words: 19), over = passage("everest close", words: 56)
        let html = "<p>" + passage("everest close", words: 30) + "</p>"
        let pages: [BraveSearch.Page] = [
            .init(title: "U", snippets: [under]), .init(title: "O", snippets: [over]),
            .init(title: "H", snippets: [#"{"everest": "close"}"#, "## Heading\n" + html])]
        let r = try await BraveSearch.shape(pages, query: "everest", cut: 0.76, embedding: embedding())
        XCTAssertEqual(r.map(\.title), ["H"])
        XCTAssertFalse(r[0].text.contains("<")); XCTAssertFalse(r[0].text.contains("#"))
        XCTAssertEqual(PassageSplitter.passages(r[0].text).count, 1, "a whole passage")
    }

    func testEveryCandidateUnderTheCutGivesAnEmptyList() async throws {
        let far = passage("everest far", words: 30)
        let r = try await BraveSearch.shape([.init(title: "A", snippets: [far]), .init(title: "B", snippets: [far])], query: "everest", cut: 0.76, embedding: embedding())
        XCTAssertEqual(r, [])
    }

    func testALongDataSnippetIsDroppedNotShaped() async throws {
        let json = "{" + (0..<40).map { "\"everest\($0)\": \"close\($0)\"" }.joined(separator: ", ") + "}"
        XCTAssertTrue(BraveSearch.isData(json))
        let r = try await BraveSearch.shape([.init(title: "J", snippets: [json])], query: "everest", cut: 0.76, embedding: embedding())
        XCTAssertEqual(r, [])
    }

    func testAnEmbeddingThatThrowsIsAFailure() async {
        let e = BraveSearch.Embedding(query: { _ in throw EmbedderError("x") }, passage: { _ in [1, 0] })
        do { _ = try await BraveSearch.shape([.init(title: "A", snippets: [passage("everest", words: 30)])], query: "everest", cut: 0.76, embedding: e); XCTFail() }
        catch { XCTAssertEqual(error as? BraveSearch.Failure, .embedding) }
    }

    func testTheCutIsReadFromTheBundledFileAndNamesTheSearchModel() throws {
        let c = try XCTUnwrap(WebCalibration.shipped, "docs/ai/evidence/K01/calibration.json is bundled under K01/")
        XCTAssertEqual(c.cut, 0.76)
        XCTAssertEqual(c.model, EmbedderModel.modelID)
        XCTAssertEqual(c.modelVersion, EmbedderModel.sha256)
    }

    // MARK: fetch

    static func okResponse(_ status: Int = 200) -> HTTPURLResponse { HTTPURLResponse(url: URL(string: "https://x")!, statusCode: status, httpVersion: nil, headerFields: nil)! }

    func testFetchStatusesAndBodies() async throws {
        let body = Data(#"{"grounding":{"generic":[{"title":"A","snippets":["s"]}]}}"#.utf8)
        let pages = try await BraveSearch.fetch(query: "q", key: "k") { _ in (body, BraveSearchTests.okResponse()) }
        XCTAssertEqual(pages.count, 1)
        for status in [401, 422, 429, 500] {
            do { _ = try await BraveSearch.fetch(query: "q", key: "k") { _ in (body, BraveSearchTests.okResponse(status)) }; XCTFail("\(status)") }
            catch { XCTAssertEqual(error as? BraveSearch.Failure, .status(status)) }
        }
        do { _ = try await BraveSearch.fetch(query: "q", key: "k") { _ in (Data("<html>".utf8), BraveSearchTests.okResponse()) }; XCTFail() }
        catch { XCTAssertEqual(error as? BraveSearch.Failure, .unreadable) }
        do { _ = try await BraveSearch.fetch(query: "q", key: "k") { _ in throw URLError(.notConnectedToInternet) }; XCTFail() }
        catch { guard case .transport? = error as? BraveSearch.Failure else { return XCTFail("\(error)") } }
    }

    func testASlowReplyEndsAtTheTimeout() async {
        let t0 = Date()
        do {
            _ = try await BraveSearch.fetch(query: "q", key: "k") { _ in try await Task.sleep(for: .seconds(10)); throw URLError(.timedOut) }
            XCTFail()
        } catch { XCTAssertEqual(error as? BraveSearch.Failure, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(t0), BraveSearch.timeout + 1)
    }
}
