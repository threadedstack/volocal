import XCTest
@testable import Volocal

final class Utf8StreamDecoderTests: XCTestCase {
    private func decode(_ s: String, _ chunking: [Int]) -> String {
        Utf8StreamDecoder.decode(Array(s.utf8), chunking: chunking).text
    }

    func testEmojiSplitAcrossOneTwoThreeByteChunks() {
        for chunking in [[1], [2], [3], [1, 2, 3], [3, 1], [2, 1, 3]] {
            XCTAssertEqual(decode("a😀b😀😀c", chunking), "a😀b😀😀c", "chunking \(chunking)")
        }
    }

    func testSingleByteChunksYieldNothingUntilScalarCompletes() {
        var d = Utf8StreamDecoder()
        let bytes = Array("😀".utf8)
        XCTAssertEqual(d.append([bytes[0]]), "")
        XCTAssertEqual(d.append([bytes[1]]), "")
        XCTAssertEqual(d.append([bytes[2]]), "")
        XCTAssertTrue(d.hasPending)
        XCTAssertEqual(d.append([bytes[3]]), "😀")
        XCTAssertFalse(d.hasPending)
    }

    func testCurlyApostropheEmDashAccentsSurvive() {
        let s = "don’t — café naïve"
        for c in [[1], [2], [3], [1, 2, 3], [5]] { XCTAssertEqual(decode(s, c), s) }
    }

    func testCJK() {
        let s = "你好，世界。こんにちは 한국어"
        for c in [[1], [2], [3], [4]] { XCTAssertEqual(decode(s, c), s) }
    }

    func testFullHarnessString() {
        let s = "don’t — café 😀 你好"
        XCTAssertEqual(decode(s, [1, 2, 3]), s)
    }

    func testInvalidByteYieldsSingleReplacement() {
        var d = Utf8StreamDecoder()
        XCTAssertEqual(d.append([0x61, 0xFF, 0x62]), "a\u{FFFD}b")
        XCTAssertEqual(d.replacementCount, 1)
        // stray continuation byte
        var e = Utf8StreamDecoder()
        XCTAssertEqual(e.append([0x80]), "\u{FFFD}")
        XCTAssertEqual(e.replacementCount, 1)
    }

    func testTruncatedSequenceFollowedByAsciiIsOneReplacement() {
        var d = Utf8StreamDecoder()
        // E2 80 (start of an em dash) then 'x': one U+FFFD for the maximal subpart, then x.
        XCTAssertEqual(d.append([0xE2, 0x80]), "")
        XCTAssertEqual(d.append([0x78]), "\u{FFFD}x")
        XCTAssertEqual(d.replacementCount, 1)
    }

    func testOverlongAndSurrogateRejected() {
        var d = Utf8StreamDecoder()
        XCTAssertEqual(d.append([0xC0, 0x80]), "\u{FFFD}\u{FFFD}")
        var e = Utf8StreamDecoder()
        XCTAssertEqual(e.append([0xED, 0xA0, 0x80]), "\u{FFFD}\u{FFFD}\u{FFFD}")
    }

    func testFlushOnTrailingPartial() {
        var d = Utf8StreamDecoder()
        XCTAssertEqual(d.append([0x68, 0x69, 0xF0, 0x9F]), "hi")
        XCTAssertEqual(d.flush(), "\u{FFFD}")
        XCTAssertEqual(d.flush(), "")
        XCTAssertEqual(d.replacementCount, 1)
    }

    func testMatchesStandardLibraryOnRandomBytes() {
        var g = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let bytes = (0..<Int.random(in: 0...40, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) }
            let r = Utf8StreamDecoder.decode(bytes, chunking: [Int.random(in: 1...5, using: &g)])
            XCTAssertEqual(r.text, String(decoding: bytes, as: UTF8.self), "bytes \(bytes)")
        }
    }

    func testNoReplacementForValidTextAnyChunking() {
        let s = "It’s a café — naïve. 😀👍🏽 你好"
        for n in 1...9 {
            let r = Utf8StreamDecoder.decode(Array(s.utf8), chunking: [n])
            XCTAssertEqual(r.text, s)
            XCTAssertEqual(r.replacements, 0)
        }
    }

    // MARK: TTSText

    func testNormalizeCurlyQuotesDashesAccents() {
        XCTAssertEqual(TTSText.normalize("It’s a café — “fine”… ok"), "It's a café - \"fine\"... ok")
    }

    func testNormalizeStripsEmojiAndMarkdown() {
        XCTAssertEqual(TTSText.normalize("**Great** job 😀👍🏽 ❤️!"), "Great job!")
        // M03 (plan): `*...*` is a stage direction and is never spoken; `**bold**` keeps its words.
        XCTAssertEqual(TTSText.normalize("Call 911 or #1 *sighs*"), "Call 911 or #1")
        XCTAssertEqual(TTSText.normalize("Call 911 or #1 **now**"), "Call 911 or #1 now")
    }

    func testNormalizeKeepsCJKAndDigits() {
        XCTAssertEqual(TTSText.normalize("你好 123"), "你好 123")
    }

    func testNormalizeKeycapAndTrademark() {
        XCTAssertEqual(TTSText.normalize("1️⃣ Brand™"), "1 Brand™")
    }

    func testSentenceBufferCJKAndUnspaced() {
        let b = SentenceBuffer(); var out: [String] = []
        b.onSentenceReady = { out.append($0) }
        b.append("你好。今天天气很好！我们走吧")
        b.flush()
        XCTAssertEqual(out, ["你好。", "今天天气很好！", "我们走吧"])
        out = []
        b.append(String(repeating: "好", count: 450))
        XCTAssertGreaterThanOrEqual(out.count, 2, "forced split without spaces")
        XCTAssertTrue(out.allSatisfy { $0.count <= 200 })
    }
}
