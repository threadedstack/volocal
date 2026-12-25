import XCTest
@testable import Volocal

/// M02: MoodTagParser. Pure logic; every case is also run at every split point.
// target: sim (no model, audio, thermal, lock or performance dependency)
final class MoodTagParserTests: XCTestCase {
    typealias C = ParsedChunk

    /// Feeds `text` in `sizes` (cycled) and merges consecutive text chunks (as `parse_test` does).
    static func parse(_ text: String, sizes: [Int] = [1000], expectTag: Bool = true, prefilled: String? = nil) -> [C] {
        var p = MoodTagParser(expectTag: expectTag, prefilled: prefilled)
        var raw: [C] = []
        let chars = Array(text)
        var i = 0, k = 0
        while i < chars.count {
            let n = max(1, sizes[k % sizes.count]); k += 1
            raw += p.feed(String(chars[i..<min(chars.count, i + n)]))
            i += n
        }
        raw += p.finish()
        return merge(raw)
    }

    static func merge(_ chunks: [C]) -> [C] {
        var out: [C] = []
        for c in chunks {
            if case let .text(t) = c, case let .text(prev)? = out.last { out[out.count - 1] = .text(prev + t) }
            else if case let .text(t) = c, t.isEmpty { continue }
            else { out.append(c) }
        }
        return out
    }

    /// Every single split point (two chunks) plus chunk sizes 1, 2, 3, 5, 7 must give the same events.
    func expect(_ text: String, _ want: [C], expectTag: Bool = true, prefilled: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Self.parse(text, expectTag: expectTag, prefilled: prefilled), want, "whole: \(text)", file: file, line: line)
        for sz in [1, 2, 3, 5, 7] {
            XCTAssertEqual(Self.parse(text, sizes: [sz], expectTag: expectTag, prefilled: prefilled), want, "chunk \(sz): \(text)", file: file, line: line)
        }
        let chars = Array(text)
        for cut in 0...chars.count {
            var p = MoodTagParser(expectTag: expectTag, prefilled: prefilled)
            let got = Self.merge(p.feed(String(chars[..<cut])) + p.feed(String(chars[cut...])) + p.finish())
            XCTAssertEqual(got, want, "split at \(cut): \(text)", file: file, line: line)
        }
    }

    func testStartTag() { expect("[mood:happy]Hello there.", [.mood(.happy, intensity: 2), .text("Hello there.")]) }
    func testStartTagWithIntensity() { expect("[mood:sad:3]Oh no.", [.mood(.sad, intensity: 3), .text("Oh no.")]) }
    func testIntensityClamps() {
        expect("[mood:sad:9]x", [.mood(.sad, intensity: 3), .text("x")])
        expect("[mood:sad:0]x", [.mood(.sad, intensity: 1), .text("x")])
    }
    func testAlias() { expect("[mood:cheerful]Hi", [.mood(.happy, intensity: 2), .text("Hi")]) }
    func testCaseAndSeparatorTolerance() {
        expect("[Mood: Happy]Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("[mood=happy]Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("  \n[MOOD:Angry:1] Hi", [.mood(.angry, intensity: 1), .text("Hi")])
    }
    func testSpecExample() {
        expect("[mood:happy:3]Great! Well [mood:sad]actually no.",
               [.mood(.happy, intensity: 3), .text("Great! Well"), .mood(.sad, intensity: 2), .text(" actually no.")])
    }
    func testNoAdjacentSpaceKeepsTextExact() {
        expect("[mood:happy]Great! Well[mood:sad]actually no.",
               [.mood(.happy, intensity: 2), .text("Great! Well"), .mood(.sad, intensity: 2), .text("actually no.")])
        expect("[mood:happy]a  b\n c", [.mood(.happy, intensity: 2), .text("a  b\n c")])
    }
    func testTwoTagsBackToBack() {
        expect("[mood:happy][mood:sad]x", [.mood(.happy, intensity: 2), .mood(.sad, intensity: 2), .text("x")])
    }
    func testTagOnly() { expect("[mood:proud:2]", [.mood(.proud, intensity: 2)]) }
    func testNoTagFlushesNeutralAndKeepsText() {
        expect("Hello there, no tag. ", [.mood(.neutral, intensity: 2), .text("Hello there, no tag. ")])
        expect("", [.mood(.neutral, intensity: 2)])
    }
    func testBracketsThatAreNotTagsStayText() {
        expect("[mood:happy]See [sic] and [1] and [ok] and [maybe].",
               [.mood(.happy, intensity: 2), .text("See [sic] and [1] and [ok] and [maybe].")])
        expect("[sic] first", [.mood(.neutral, intensity: 2), .text("[sic] first")])
        expect("[mood:happy]a [b c] d", [.mood(.happy, intensity: 2), .text("a [b c] d")])
        expect("[mood:happy]the moody (mooding) one", [.mood(.happy, intensity: 2), .text("the moody (mooding) one")])
    }
    func testStartBracketWithMoodFirstWordIsTheTag() {
        var p = MoodTagParser()
        XCTAssertEqual(p.feed("[neutral: attentive] Hi."), [.mood(.neutral, intensity: 2), .text("Hi.")])
        var q = MoodTagParser()
        XCTAssertEqual(q.feed("[Note: this] Hi."), [.mood(.neutral, intensity: 2), .text("[Note: this] Hi.")])
        // Mid-reply the compound form is ordinary text again.
        var r = MoodTagParser(expectTag: false)
        XCTAssertEqual(r.feed("Ok [happy: yes] go."), [.text("Ok [happy: yes] go.")])
    }

    func testBareExactOrAliasConsumed() {
        expect("[happy]Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("[mood:happy]Hi [cheerful] there", [.mood(.happy, intensity: 2), .text("Hi"), .mood(.happy, intensity: 2), .text(" there")])
    }
    func testMalformedNeverReachText() {
        expect("**[mood: happy]** Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("(mood: sad) Hi", [.mood(.sad, intensity: 2), .text("Hi")])
        expect("[mood:very happy]Hi", [.mood(Mood.resolve("very happy"), intensity: 2), .text("Hi")])
        expect("[mood:]Hi", [.mood(.neutral, intensity: 2), .text("Hi")])
        expect("[mood]Hi", [.mood(.neutral, intensity: 2), .text("Hi")])
        expect("[mood:happpy]Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("[mood:zzzzqqq]Hi", [.mood(.neutral, intensity: 2), .text("Hi")])
    }
    func testUnterminatedDroppedAtEnd() {
        expect("[mood:happy]Hi [mood:sa", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("[mood:ha", [.mood(.neutral, intensity: 2)])
        expect("[mood:happy]Hi [mo", [.mood(.happy, intensity: 2), .text("Hi")])
    }
    func testTrailingLoneBracketsAreText() {
        expect("[mood:happy]Hi [", [.mood(.happy, intensity: 2), .text("Hi [")])
        expect("[mood:happy]Hi (", [.mood(.happy, intensity: 2), .text("Hi (")])
        expect("[mood:happy]Hi (mo", [.mood(.happy, intensity: 2), .text("Hi (mo")])
    }
    func testOrdinaryWordsAreNotBareTags() {
        expect("[none] [default] [calm] x", [.mood(.neutral, intensity: 2), .text("[none] [default] [calm] x")])
        expect("[mood:happy]press [default]", [.mood(.happy, intensity: 2), .text("press [default]")])
        expect("[mood:calm]Hi", [.mood(.relieved, intensity: 2), .text("Hi")])
    }
    func testForeignWordTagWithExactMoodIsConsumedMidStream() {
        expect("[mood:happy]Hi!\n\n[whisper:excited:4]I can", [.mood(.happy, intensity: 2), .text("Hi!"), .mood(.excited, intensity: 3), .text("\n\nI can")])
        expect("[mood:happy]Hi [softly:sad] there", [.mood(.happy, intensity: 2), .text("Hi"), .mood(.sad, intensity: 2), .text(" there")])
        expect("[mood:happy]see [note: 3] and [a:b]", [.mood(.happy, intensity: 2), .text("see [note: 3] and [a:b]")])
    }
    func testForeignWordTagWithAMoodListIsConsumedMidStream() {
        // Seen from the default model on the iPhone: the bracket was spoken aloud.
        expect("[mood: excited] I'm ready!\n[feelings: mischievous, playful] Let's go.",
               [.mood(.excited, intensity: 2), .text("I'm ready!"), .mood(.mischievous, intensity: 2), .text("\nLet's go.")])
        expect("[mood:happy]see [note: one, two] ok", [.mood(.happy, intensity: 2), .text("see [note: one, two] ok")])
    }
    func testMultiWordForeignTagIsConsumedWhenStreamedInPieces() {
        // A two-word tag word ("[New tag:joyful:3]") must be held across the space, whatever the chunking.
        let src = "[mood:happy]Wow!\n\n[New tag:joyful:3] A puppy! [see below] ok"
        for sz in [1, 2, 5, 1000] {
            var p = MoodTagParser(); var raw: [C] = []; let chars = Array(src); var i = 0
            while i < chars.count { raw += p.feed(String(chars[i..<min(chars.count, i + sz)])); i += sz }
            raw += p.finish()
            let text = raw.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
            XCTAssertFalse(text.contains("New tag"), "chunk \(sz): \(text)")
            XCTAssertTrue(text.contains("[see below]"), "chunk \(sz): \(text)")
            XCTAssertTrue(raw.contains(.mood(.joyful, intensity: 3)), "chunk \(sz)")
        }
    }
    func testEllipsisStageNoteIsNeverSpoken() {
        // M03 compliance reply (iPhone, batch2): the model wrote a bracketed stage note mid-reply.
        let src = "[mood:frustrated] I feel like a frustrated programmer when you keep hitting that red error bar with your eyes closed.\n[continuing...] Would you like me to suggest a few different syntax fixes to help you debug this"
        for sz in [1, 2, 7, 1000] {
            var p = MoodTagParser(); var raw: [C] = []; let chars = Array(src); var i = 0
            while i < chars.count { raw += p.feed(String(chars[i..<min(chars.count, i + sz)])); i += sz }
            raw += p.finish()
            let text = raw.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
            XCTAssertFalse(text.contains("[") || text.contains("]") || text.contains("continuing"), "chunk \(sz): \(text)")
            XCTAssertTrue(text.contains("closed.\nWould you like"), "chunk \(sz): \(text)")
            XCTAssertEqual(raw.filter { if case .mood = $0 { return true } else { return false } }.count, 1, "chunk \(sz)")
        }
        var p = MoodTagParser(); var out = p.feed("[mood:happy]ok [see below] and [pause…] done") + p.finish()
        let txt = out.compactMap { if case let .text(t) = $0 { return t } else { return nil } }.joined()
        XCTAssertEqual(txt, "ok [see below] and done"); out = []
    }
    func testSeparatorSurvivesAroundTag() {
        // Joining every .text chunk must never fuse words.
        for (src, want) in [("[mood:happy]I [mood:sad] think", "I think"), ("[mood:happy]I[mood:sad] think", "I think"),
                            ("[mood:happy]I [mood:sad]think", "I think"), ("[mood:happy]I  [mood:sad]  think", "I  think"),
                            ("[mood:happy]a.\n\n[mood:sad]b", "a.\n\nb"), ("[mood:happy]a [mood:sad][mood:love] b", "a b")] {
            for sz in [1, 3, 1000] {
                var p = MoodTagParser(); var raw: [C] = []; let chars = Array(src); var i = 0
                while i < chars.count { raw += p.feed(String(chars[i..<min(chars.count, i + sz)])); i += sz }
                raw += p.finish()
                let joined = raw.compactMap { c -> String? in if case let .text(t) = c { return t }; return nil }.joined()
                XCTAssertEqual(joined, want, "\(src) sz \(sz)")
            }
        }
    }
    func testNoSeparatorBeforeLeadingOrAfterTrailingTag() {
        expect("[mood:happy]Hi [mood:sad]", [.mood(.happy, intensity: 2), .text("Hi"), .mood(.sad, intensity: 2)])
        expect("[mood:happy] [mood:sad] Hi", [.mood(.happy, intensity: 2), .mood(.sad, intensity: 2), .text("Hi")])
    }
    func testWrapperStarsOnlyWhenBalanced() {
        expect("**[mood:happy]**Hi", [.mood(.happy, intensity: 2), .text("Hi")])
        expect("[mood:happy]*waves* hi", [.mood(.happy, intensity: 2), .text("*waves* hi")])
        expect("**[mood:happy]*bold* hi", [.mood(.happy, intensity: 2), .text("*bold* hi")])
    }
    func testWhitespaceOnlyStreamIsCapped() {
        var p = MoodTagParser()
        var out: [C] = []
        for _ in 0..<(MoodTagParser.maxWS + 5) { out += p.feed(" ") }
        XCTAssertEqual(out.first, .mood(.neutral, intensity: 2), "neutral released once blanks exceed the cap")
        XCTAssertFalse(Self.merge(out).dropFirst().isEmpty)
    }
    func testLoneBracketReleasedAtOnceUnlessItCanBecomeAForeignTag() {
        var p = MoodTagParser()
        let a = p.feed("[mood:happy]ok ")
        // `[x` could still become `[x:mood:n]`: held, then released as text at the end or at the first non-tag char.
        let held = p.feed("[x")
        XCTAssertEqual(Self.merge(a + held), [.mood(.happy, intensity: 2), .text("ok")])
        XCTAssertEqual(Self.merge(a + held + p.finish()), [.mood(.happy, intensity: 2), .text("ok [x")])
        var q = MoodTagParser()
        let b = q.feed("[mood:happy]ok ")
        XCTAssertEqual(Self.merge(b + q.feed("[x, y")), [.mood(.happy, intensity: 2), .text("ok [x, y")])
    }
    func testNoLatencyForPlainText() {
        var p = MoodTagParser()
        let out = p.feed("Hello")
        XCTAssertEqual(out, [.mood(.neutral, intensity: 2), .text("Hello")])
        XCTAssertEqual(p.feed(" world and more"), [.text(" world and more")], "plain text is released within one chunk")
    }
    func testStartHoldsOnlyWhilePrefixOfTag() {
        var p = MoodTagParser()
        XCTAssertEqual(p.feed("  "), [])
        XCTAssertEqual(p.feed("[mo"), [])
        XCTAssertEqual(p.feed("od:happy"), [])
        XCTAssertEqual(p.feed("]"), [.mood(.happy, intensity: 2)])
        var q = MoodTagParser()
        XCTAssertEqual(q.feed(" Hi"), [.mood(.neutral, intensity: 2), .text(" Hi")])
    }
    func testOverlongRunFlushedAsText() {
        let junk = String(repeating: "a", count: 60)
        let got = Self.parse("[mood:happy]x [mood:\(junk)] y")
        XCTAssertEqual(got.first, .mood(.happy, intensity: 2))
        XCTAssertTrue(got.contains { if case let .text(t) = $0 { return t.contains(junk) }; return false })
    }
    /// X05 gate (Llama 3.2): the reply `[mood: Relieved, feeling a sense of relief ...` never closes its tag. The mood name is
    /// the tag; the prose after it is the reply. No bracket or keyword reaches the spoken text.
    func testOverlongTagWithMoodNameIsConsumedNotSpoken() {
        let reply = "[mood: Relieved, feeling a sense of relief wash over you after a long"
        let want: [C] = [.mood(.relieved, intensity: 2), .text("feeling a sense of relief wash over you after a long")]
        expect(reply, want)
        expect("[mood:happy]Hi " + reply, [.mood(.happy, intensity: 2), .text("Hi"), .mood(.relieved, intensity: 2), .text(" feeling a sense of relief wash over you after a long")])
        var p = MoodTagParser()
        let spoken = (p.feed(reply) + p.finishForSpeech()).compactMap { c -> String? in if case let .text(t) = c { return t } else { return nil } }.joined()
        XCTAssertEqual(spoken, "feeling a sense of relief wash over you after a long")
    }
    func testOverlongTagVariants() {
        let prose = "feeling a sense of relief wash over you after a long"
        // A closer that arrives after the hold limit is dropped, never spoken; every split point agrees.
        expect("[mood: Relieved, feeling a sense of relief w] tail", [.mood(.relieved, intensity: 2), .text("feeling a sense of relief w tail")])
        // The closer exactly at offset 41 is still a normal closed tag, whole or char by char.
        let at41 = "[mood: Relieved, feeling a sense of relie] tail"
        XCTAssertEqual(at41.firstIndex(of: "]").map { at41.distance(from: at41.startIndex, to: $0) }, 41)
        expect(at41, [.mood(.neutral, intensity: 2), .text("tail")])
        // Intensity written after the name.
        expect("[mood: Relieved:3, \(prose)", [.mood(.relieved, intensity: 3), .text(prose)])
        // A first word that is no mood: the opener is still never spoken.
        expect("[mood: feeling relieved after a long walk home today", [.mood(.neutral, intensity: 2), .text("feeling relieved after a long walk home today")])
        // Only the square-bracket form takes this path.
        XCTAssertTrue(Self.parse("(mood: Relieved, \(prose)").contains { if case let .text(t) = $0 { return t.contains("(mood:") }; return false })
    }
    func testHoldNeverExceedsLimit() {
        var p = MoodTagParser()
        _ = p.feed("[mood:happy]")
        var emitted = 0, fed = 0
        for ch in "[mood:" + String(repeating: "b", count: 100) {
            fed += 1
            for c in p.feed(String(ch)) { if case let .text(t) = c { emitted += t.count } }
            XCTAssertLessThanOrEqual(fed - emitted, MoodTagParser.maxHold + 2, "held \(fed - emitted) chars")
        }
        XCTAssertGreaterThan(emitted, 0)
    }
    func testBracketThatEndsTheStreamIsNotSpoken() {
        for size in [1000, 1, 3] {
            var p = MoodTagParser()
            var chunks: [C] = []
            let chars = Array("[mood:surprised] This must be so hard for you.  \n[")
            var i = 0
            while i < chars.count { chunks += p.feed(String(chars[i..<min(chars.count, i + size)])); i += size }
            chunks += p.finishForSpeech()
            let spoken = chunks.compactMap { c -> String? in if case let .text(t) = c { return t } else { return nil } }.joined()
            XCTAssertEqual(spoken, "This must be so hard for you.", "size \(size)")
        }
    }
    func testLongPlainStreamHasNoLatency() {
        var p = MoodTagParser()
        _ = p.feed("Hi ")
        for _ in 0..<200 {
            let out = p.feed("word ")
            XCTAssertEqual(out, [.text(" word")], "trailing blank is held only until the next character")
        }
    }
    func testResetExpectTagFalseInjectsNoNeutral() {
        var p = MoodTagParser()
        _ = p.feed("[mood:happy]Hello [mood:s")
        p.resetForNewTurn(expectTag: false)
        XCTAssertEqual(Self.merge(p.feed("tuff") + p.finish()), [.text("tuff")])
    }
    func testResetNewTurnRearms() {
        var p = MoodTagParser()
        _ = p.feed("[mood:happy]Hello")
        p.resetForNewTurn(expectTag: true)
        XCTAssertEqual(Self.merge(p.feed("[mood:sad]Hi") + p.finish()), [.mood(.sad, intensity: 2), .text("Hi")])
    }
    func testPrefilled() {
        // The backend prefilled "[mood:" so the model's first tokens are the rest of the tag.
        expect("happy:3]Hello", [.mood(.happy, intensity: 3), .text("Hello")], prefilled: "[mood:")
        expect("sad]Hello", [.mood(.sad, intensity: 2), .text("Hello")], prefilled: "[mood:")
    }
    func testUnicodeTextPreserved() {
        expect("[mood:love]Café ☕ 你好 [mood:joyful]ok", [.mood(.love, intensity: 2), .text("Café ☕ 你好"), .mood(.joyful, intensity: 2), .text(" ok")])
    }
    func testEveryMoodName() {
        for m in Mood.allCases { expect("[mood:\(m.rawValue):1]x", [.mood(m, intensity: 1), .text("x")]) }
    }

    // MARK: TTSText bracket stripping (R2)
    func testTTSTextNeverSpeaksBrackets() {
        XCTAssertEqual(TTSText.normalize("Hi [mood:happy] there"), "Hi there")
        XCTAssertEqual(TTSText.normalize("Hi [mood:ha"), "Hi")
        XCTAssertEqual(TTSText.normalize("Hi [m"), "Hi")
        XCTAssertEqual(TTSText.normalize("Hi [sic] [1] [happy]"), "Hi sic 1")
        XCTAssertEqual(TTSText.normalize("Hi ["), "Hi")
        XCTAssertEqual(TTSText.normalize("a ] b"), "a b")
    }

    func testNearMissNamesSmallModelsWriteResolve() {
        XCTAssertEqual(Mood.resolveExact("amazement"), .amazed)
        XCTAssertEqual(Mood.resolveExact("amused"), .playful)
        XCTAssertEqual(Mood.resolveExact("Stern"), .determined)
        XCTAssertEqual(Mood.resolveExact("shaky"), .anxious)
        XCTAssertNil(Mood.resolveExact("nervous and anxious"), "a phrase is not a name")
        XCTAssertEqual(Mood.resolve("nervous and anxious"), .anxious)
        XCTAssertEqual(Mood.resolve("very happy indeed"), .neutral, "a phrase with any other word is no list")
        XCTAssertNil(Mood.resolveBare("pride"), "an ordinary noun stays text as a bare [word]")
    }
}
