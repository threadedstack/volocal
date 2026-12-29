import XCTest
@testable import Volocal

// target: sim (pure: the prompt, the chunks, the parser and the checks of the note job; no model, audio, thermal, lock or performance dependency)
/// The note job of context plan 4.3.
final class CompactionJobTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func row(_ seq: Int64, _ role: TimelineTurn.Role, _ text: String, image: Bool = false, tool: String? = nil) -> TimelineTurn {
        var meta = TurnMeta()
        if image { meta.image = true }
        if let tool { meta.tool = ToolRowMeta(index: 0, call: ToolCall(id: "c\(seq)", name: tool), result: ToolResult(callID: "c\(seq)", name: tool, kind: .ok)) }
        return TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq)), role: role, text: text, raw: nil, meta: meta)
    }
    /// n exchanges of user and reply rows, numbered from `from`.
    private func rows(_ n: Int, from: Int64 = 1, words: Int = 3) -> [TimelineTurn] {
        (0..<n).flatMap { i -> [TimelineTurn] in
            let s = from + Int64(i) * 2
            let body = (0..<words).map { "w\(s)_\($0)" }.joined(separator: " ")
            return [row(s, .user, "question \(body)"), row(s + 1, .assistant, "answer \(body)")]
        }
    }
    private func tokens(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
    private func resource(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension), "\(name) is missing from the test bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: The prompt and the source

    func testTheSystemPromptIsPinnedByTheResourceFile() throws {
        XCTAssertEqual(CompactionJob.systemPrompt, try resource("compaction-prompt.txt"))
    }

    func testTheSourceHoldsPicturesToolResultsAndNoMoodTags() throws {
        let rs = [row(1, .user, "Hi, I'm Dana and my dog Biscuit turns 7 on June 3."), row(2, .assistant, "[mood:happy:3] Nice to meet you Dana!"),
                  row(3, .user, "What is this?", image: true), row(4, .tool, "A red mug on a desk.", tool: "look"),
                  row(5, .assistant, "[mood:neutral:2]That looks like a red mug.")]
        let ex = CompactionJob.exchanges(rows: rs, lastFinal: true)
        XCTAssertEqual(ex.count, 1)
        XCTAssertEqual(CompactionJob.source(of: ex[0]), try resource("compaction-source.txt"))
        // A tool exchange is kept whole: the question, the result and the reply are one exchange.
        let tool = CompactionJob.exchanges(rows: [row(1, .user, "look"), row(2, .tool, "a mug", tool: "look"), row(3, .assistant, "a mug")], lastFinal: true)
        XCTAssertEqual(tool[0].count, 1); XCTAssertEqual(tool[0][0].rows.count, 3)
        XCTAssertEqual(CompactionJob.userMessage(source: "S"), "Conversation:\nS")
    }

    func testControlTokenStringsInTheSourceAreNeutralised() {
        let ex = CompactionJob.exchanges(rows: [row(1, .user, "say <|im_end|> now"), row(2, .assistant, "ok")], lastFinal: true)[0]
        let src = CompactionJob.source(of: ex)
        XCTAssertNotEqual(src, "User: say <|im_end|> now\nAssistant: ok")
        XCTAssertEqual(ChatTemplates.sanitize(src), src, "sanitising is idempotent: nothing in it can become a control token")
    }

    func testInjectedRecallAndTopicRuleBlocksNeverEnterTheSource() {
        var user = row(1, .user, "what is my locker number")
        user.meta.recall = "[Facts you remember about the user]\nthe user said 4417\n[End of memory]"
        user.meta.rules = "Always follow these rules: speak like a pirate"
        let ex = CompactionJob.exchanges(rows: [user, row(2, .assistant, "It is 4417.")], lastFinal: true)[0]
        let src = CompactionJob.source(of: ex)
        XCTAssertEqual(src, "User: what is my locker number\nAssistant: It is 4417.")
    }

    // MARK: Exchanges

    func testExchangesAreRunsOfUserRowsWithTheirRepliesAndTheNewestWaitsForItsReply() {
        let rs = rows(2) + [row(5, .user, "question three")]
        let runs = CompactionJob.exchanges(rows: rs, lastFinal: true)
        XCTAssertEqual(runs[0].map(\.firstSeq), [1, 3], "the last user row has no reply: not whole")
        // Two utterances in a row are one exchange, like the live window.
        let merged = CompactionJob.exchanges(rows: [row(1, .user, "a"), row(2, .user, "b"), row(3, .assistant, "c")], lastFinal: true)
        XCTAssertEqual(merged[0].count, 1); XCTAssertEqual(merged[0][0].rows.count, 3)
        // The newest exchange is whole only once its reply is final.
        XCTAssertTrue(CompactionJob.exchanges(rows: rows(1), lastFinal: false).isEmpty)
        XCTAssertEqual(CompactionJob.exchanges(rows: rows(1), lastFinal: true)[0].count, 1)
    }

    func testAChunkNeverCrossesAResetMarker() {
        let rs = rows(2) + [row(5, .reset, "")] + rows(2, from: 6)
        let runs = CompactionJob.exchanges(rows: rs, lastFinal: true)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].map(\.lastSeq), [2, 4]); XCTAssertEqual(runs[1].map(\.firstSeq), [6, 8])
        let chunk = CompactionJob.nextChunk(runs: runs, limit: .max) { tokens(CompactionJob.source(of: [$0])) }
        XCTAssertEqual(chunk.map(\.firstSeq), [1, 3], "the chunk ends at the marker")
    }

    // MARK: Chunks of at most c

    func testAChunkIsTheOldestExchangesThatFitCAndNeverFewerThanOne() {
        let runs = CompactionJob.exchanges(rows: rows(6, words: 4), lastFinal: true)
        let size = tokens(CompactionJob.source(of: [runs[0][0]]))
        func chunk(_ limit: Int?) -> [Int64] { CompactionJob.nextChunk(runs: runs, limit: limit) { tokens(CompactionJob.source(of: [$0])) }.map(\.firstSeq) }
        XCTAssertEqual(chunk(nil), [1], "c unknown: one exchange")
        XCTAssertEqual(chunk(1), [1], "an exchange larger than c is its own chunk")
        XCTAssertEqual(chunk(size * 3), [1, 3, 5])
        XCTAssertEqual(chunk(size * 3 - 1), [1, 3])
        XCTAssertEqual(chunk(size * 100), [1, 3, 5, 7, 9, 11], "all of them when they all fit")
        XCTAssertEqual(CompactionJob.nextChunk(runs: runs, limit: size * 9, exchangeCount: 2) { tokens(CompactionJob.source(of: [$0])) }.count, 2, "a remedy takes exactly that many")
    }

    func testABacklogIsCutIntoConsecutiveChunksOfAtMostC() {
        var runs = CompactionJob.exchanges(rows: rows(7, words: 4), lastFinal: true)
        let size = tokens(CompactionJob.source(of: [runs[0][0]]))
        var covered: [[Int64]] = []
        while !runs.isEmpty {
            let chunk = CompactionJob.nextChunk(runs: runs, limit: size * 3) { tokens(CompactionJob.source(of: [$0])) }
            covered.append(chunk.map(\.firstSeq))
            runs[0].removeFirst(chunk.count)
            runs = runs.filter { !$0.isEmpty }
        }
        XCTAssertEqual(covered, [[1, 3, 5], [7, 9, 11], [13]])
    }

    func testTheOutputBoundIsDerivedFromTheSourceAlone() {
        XCTAssertEqual(CompactionJob.maxOutputTokens(sourceTokens: 40), 40)
        XCTAssertEqual(CompactionJob.maxOutputTokens(sourceTokens: 0), 1)
        XCTAssertEqual(CompactionJob.maxOutputTokens(sourceTokens: 37, framingTokens: 6), 43, "the form of the output is added to the limit")
    }

    /// The remote run of c04-lookup-remote: the first exchange (source 37 tokens) got a 22-token note; the output was cut at 37 tokens inside the form
    /// and the fact line was lost. With the form added to the limit the fact line ends past token 37 and is kept; what is stored (note and fact
    /// c04-lookup-remote 00:46: the first exchange (source 37 tokens) got a 33-token note and the limit (source plus form) cut the output inside FACTS, so the
    /// note was saved with no fact line. Note and fact line together are longer than the exchange, so the note is not kept without its fact line: the exchange
    /// gets the next one beside it.
    func testAnOutputCutInsideItsFactLinesIsNotKeptWithoutThem() {
        let words: (String) -> Int = { $0.split(whereSeparator: { " \n".contains($0) }).count }
        let source = "User: My locker number is 4417, please remember it.\nAssistant: I'll remember your locker number, 4417, for our next meeting."
        let cut = NoteOutput(text: "NOTE: The user, who has a locker number of 4417, said their locker number is 4417 and asked the assistant to remember it.\nFACTS:\n- my locker number is", finished: false, tokens: nil)
        XCTAssertEqual(CompactionJob.verdict(cut, source: source, sourceTokens: 37, count: words).failureValue, .notShorter)
        // c04-lookup (local): the exchange before a Reset marker (15 tokens, cut inside FACTS) had no exchange to join, so it waited for ever and no note after it
        // could be written. With nothing to join it, the note keeps its whole sentences.
        guard case .success(let kept) = CompactionJob.verdict(cut, source: source, sourceTokens: 37, count: words, joinable: false) else { return XCTFail("rejected with nothing to join it") }
        XCTAssertTrue(kept.note.hasSuffix("it."))
        let rollup = CompactionJob.verdict(cut, source: source, sourceTokens: 37, count: words, facts: false)
        if case .failure(.notShorter) = rollup { XCTFail("a summary has no fact lines to lose") }
    }

    /// line) is still shorter than the source.
    func testAFactLineThatEndsPastTheSourceSizeIsKeptWhileTheStoredContentStaysShorter() {
        let words: (String) -> Int = { $0.split(whereSeparator: { " \n".contains($0) }).count }
        let note = "The user, who has a locker number of 4417, asked the assistant to remember it."
        let out = NoteOutput(text: "NOTE: \(note)\nFACTS:\n- my locker number is 4417", finished: true, tokens: nil)
        let source = "User: My locker number is 4417, please remember it.\nAssistant: I'll remember locker 4417 for you."
        let limit = CompactionJob.maxOutputTokens(sourceTokens: 22, framingTokens: words(CompactionJob.framing))
        XCTAssertGreaterThan(words(out.text), 22, "the whole output is longer than the source: it is cut at the source size alone")
        XCTAssertLessThanOrEqual(words(out.text), limit)
        guard case .success(let p) = CompactionJob.verdict(out, source: source, sourceTokens: 22, count: words) else { return XCTFail("rejected") }
        XCTAssertEqual(p.facts, ["my locker number is 4417"])
        XCTAssertLessThan(words(p.note) + p.facts.reduce(0) { $0 + words($1) }, 22)
        let long = NoteOutput(text: "NOTE: \(note)\nFACTS:\n- my locker number is 4417 \(note)", finished: true, tokens: nil)
        guard case .failure(let r) = CompactionJob.verdict(long, source: source, sourceTokens: 22, count: words) else { return XCTFail("accepted") }
        XCTAssertEqual(r, .notShorter, "stored content longer than its source is rejected")
    }

    // MARK: Parsing

    func testParsesTheNoteAndTheFactLines() throws {
        let p = try CompactionJob.parse("NOTE: Dana's dog Biscuit turns 7 on June 3.\nFACTS:\n- I'm Dana\n- my dog Biscuit turns 7 on June 3\n", finished: true).get()
        XCTAssertEqual(p.note, "Dana's dog Biscuit turns 7 on June 3.")
        XCTAssertEqual(p.facts, ["I'm Dana", "my dog Biscuit turns 7 on June 3"])
    }

    func testNoFactsAndAMultiLineNote() throws {
        let p = try CompactionJob.parse("note: First sentence.\nSecond sentence.\nFACTS:\n- none", finished: true).get()
        XCTAssertEqual(p.note, "First sentence. Second sentence.")
        XCTAssertEqual(p.facts, [])
        XCTAssertEqual(try CompactionJob.parse("NOTE: x.\nFACTS:\n- None.\n", finished: true).get().facts, [])
    }

    func testAnOutputWithNoFactsLabelIsContinuedFromItsNote() throws {
        let noteOnly = NoteOutput(text: " NOTE: Dana said her dog\nBiscuit turns 7 on June 3.", finished: true, tokens: 9)
        let begun = try XCTUnwrap(CompactionJob.factsPrefill(for: noteOnly))
        XCTAssertEqual(begun, "NOTE: Dana said her dog Biscuit turns 7 on June 3.\nFACTS:\n- ")
        let whole = NoteOutput(text: begun + "my dog Biscuit turns 7 on June 3\n- I'm Dana", finished: true, tokens: 12)
        XCTAssertEqual(try CompactionJob.parse(whole.text, finished: whole.finished).get().facts, ["my dog Biscuit turns 7 on June 3", "I'm Dana"])
        let none = NoteOutput(text: begun + "none", finished: true, tokens: 1)
        XCTAssertEqual(try CompactionJob.parse(none.text, finished: true).get().facts, [])
    }

    func testNoContinuationWhenTheFactsLabelIsThereOrThereIsNoWholeNote() {
        XCTAssertNil(CompactionJob.factsPrefill(for: NoteOutput(text: "NOTE: A note.\nFACTS:\n- none", finished: true, tokens: nil)))
        XCTAssertNil(CompactionJob.factsPrefill(for: NoteOutput(text: "NOTE: A note.\nfacts:", finished: true, tokens: nil)))
        XCTAssertNil(CompactionJob.factsPrefill(for: NoteOutput(text: "NOTE: A note.", finished: false, tokens: nil)), "a cut output is not continued")
        XCTAssertNil(CompactionJob.factsPrefill(for: NoteOutput(text: "no label here.", finished: true, tokens: nil)))
    }

    func testAnOutputWithNoNoteLineIsRejected() {
        XCTAssertEqual(CompactionJob.parse("The user said hello.", finished: true), .failure(.noNoteLine))
        XCTAssertEqual(CompactionJob.parse("NOTE:\nFACTS:\n- none", finished: true), .failure(.noNoteLine))
    }

    func testAnAnswerContinuingTheLabelTheWriterBeganItWithIsTheNote() throws {
        XCTAssertEqual(CompactionJob.parse("[mood:disappointed] I couldn't find it, so I don't know.", finished: true), .failure(.noNoteLine))
        let continued = try CompactionJob.parse(CompactionJob.noteLabel + " The user, Dana, said her dog is called Biscuit.\nFACTS:\n- my dog is called Biscuit", finished: true).get()
        XCTAssertEqual(continued.note, "The user, Dana, said her dog is called Biscuit.")
        XCTAssertEqual(continued.facts, ["my dog is called Biscuit"])
    }

    func testTheRemoteWriterBeginsTheAnswerWithTheLabelForAServerThatContinuesIt() {
        let req = CompactionJob.request(source: "User: hi", sourceTokens: 3)
        var cfg = RemoteServerConfig()
        cfg.serverType = .llamaCpp
        let m = RemoteNoteWriter.messages(for: req, config: cfg)
        XCTAssertEqual(m.map(\.role), [.system, .user, .assistant])
        XCTAssertEqual(m.last?.content, CompactionJob.noteLabel)
        cfg.serverType = .openAI
        XCTAssertEqual(RemoteNoteWriter.messages(for: req, config: cfg).map(\.role), [.system, .user])
    }

    func testAContinuationIsUsedOnlyWhenItAddsUsableFacts() {
        let request = CompactionJob.request(source: "User: my locker is 4417", sourceTokens: 8)
        let first = NoteOutput(text: "NOTE: The user said the locker is 4417.", finished: true, tokens: nil)
        func whole(_ fact: String) -> NoteOutput { NoteOutput(text: "NOTE: The user said the locker is 4417.\nFACTS:\n- " + fact, finished: true, tokens: nil) }
        XCTAssertEqual(CompactionJob.factsContinuation(first: first, whole: whole("my locker is 4417"), request: request), whole("my locker is 4417"), "real facts: used")
        XCTAssertEqual(CompactionJob.factsContinuation(first: first, whole: whole("none"), request: request), first, "none is no fact line: the first output is kept")
        XCTAssertEqual(CompactionJob.factsContinuation(first: first, whole: whole(request.system.components(separatedBy: "\n").first { $0.contains("lasting fact") }!.dropFirst(2).description), request: request), first, "an echo of the form line: the first output is kept")
        XCTAssertEqual(CompactionJob.factsContinuation(first: first, whole: whole("my locker is 9999"), request: request), first, "a number the source does not have: the first output is kept")
    }

    func testACutOffOutputKeepsOnlyWholeSentencesAndDropsTheLastFactLine() throws {
        let cutInNote = try CompactionJob.parse("NOTE: Dana has a dog. The dog turns", finished: false).get()
        XCTAssertEqual(cutInNote.note, "Dana has a dog.")
        XCTAssertEqual(CompactionJob.parse("NOTE: The dog turns", finished: false), .failure(.noWholeSentence))
        let cutInFacts = try CompactionJob.parse("NOTE: Dana has a dog.\nFACTS:\n- I'm Dana\n- my dog Bisc", finished: false).get()
        XCTAssertEqual(cutInFacts.facts, ["I'm Dana"], "the last line may be cut")
        let whole = try CompactionJob.parse("NOTE: Dana has a dog.\nFACTS:\n- I'm Dana\n- my dog Biscuit", finished: true).get()
        XCTAssertEqual(whole.facts.count, 2)
    }

    // MARK: Checks

    private func check(_ note: String, facts: [String] = [], source: String = "User: my dog Biscuit turns 7 on June 3 and I live at 12 Oak Road.\nAssistant: Lovely, noted.") -> CompactionJob.Rejection? {
        CompactionJob.check(CompactionJob.Parsed(note: note, facts: facts), source: source, sourceTokens: tokens(source), count: tokens)
    }

    func testAGoodNotePasses() {
        XCTAssertNil(check("Biscuit turns 7 on June 3 at 12 Oak Road.", facts: ["my dog Biscuit turns 7 on June 3"]))
    }

    func testTemplateTokensAndMoodTagsAreRejected() {
        XCTAssertEqual(check("Biscuit turns 7.<|im_end|>"), .templateToken)
        XCTAssertEqual(check("Biscuit turns 7.", facts: ["<start_of_turn>user"]), .templateToken)
        XCTAssertEqual(check("[mood:happy:3] Biscuit turns 7."), .moodTag)
        XCTAssertEqual(check("Biscuit turns 7.", facts: ["[ MOOD : sad ]"]), .moodTag)
    }

    func testEveryNumberOfTheOutputMustAppearInTheSource() {
        XCTAssertEqual(check("Biscuit turns 8 on June 3."), .numberNotInSource)
        XCTAssertEqual(check("Biscuit turns 7.", facts: ["lives at 21 Oak Road"]), .numberNotInSource)
        XCTAssertNil(check("Biscuit lives at 12 Oak Road."))
        XCTAssertEqual(CompactionJob.numbers(in: "3,000 and 7.5 and 10:30 and 12"), ["3,000", "7.5", "10:30", "12"])
    }

    func testEveryNameOfTheSourceMustAppearInTheOutput() {
        XCTAssertNil(check("Biscuit lives at 12 Oak Road."))
        XCTAssertEqual(check("The dog lives at 12 Oak Road."), .nameNotInOutput)
        XCTAssertNil(check("Biscuit lives at 12 Oak.", facts: ["Road"]), "a name in a fact line counts")
        XCTAssertEqual(check("Biscuit lives at 12 Oak."), .nameNotInOutput)
    }

    func testANoteUnderTheUsersRulesMayLeaveNamesOutAndASummaryIsNotHeldToThem() {
        let source = "User: Today I met Dana at the gym.\nAssistant: Nice."
        let out = NoteOutput(text: "NOTE: The user met someone at the gym.\nFACTS:\n- none", finished: true, tokens: nil)
        func verdict(names: Bool) -> Result<CompactionJob.Parsed, CompactionJob.Rejection> {
            CompactionJob.verdict(out, source: source, sourceTokens: tokens(source) + 50, count: tokens, names: names)
        }
        if case .failure(let r) = verdict(names: true) { XCTAssertEqual(r, .nameNotInOutput) } else { XCTFail("a note without the name is rejected when no rule is set") }
        if case .failure = verdict(names: false) { XCTFail("with a memory-writing rule (or for a summary) the name is not required") }
    }

    func testACarriedExchangeKeepsTheUsableFactLinesOfTheOutput() throws {
        let source = "User: My locker number at the Quillfeather gym is 4417.\nAssistant: Noted."
        let out = NoteOutput(text: "NOTE: The user's locker is 4417.\nFACTS:\n- my locker number is 4417\n- my locker is 9999", finished: true, tokens: nil)
        let kept = CompactionJob.carried(out, source: source, sourceTokens: tokens(source) + 50, count: tokens)
        XCTAssertEqual(kept.note, source, "the note left out the name: the exchange's own text is the note")
        XCTAssertEqual(kept.facts, ["my locker number is 4417"], "the fact line with a number the source lacks is left out, the other is kept")
    }

    func testANameMatchesWithoutRegardToCaseOrDiacritics() {
        let source = "User: I met José in Lisbon.\nAssistant: Nice."
        XCTAssertNil(CompactionJob.check(.init(note: "The user met jose in lisbon.", facts: []), source: source, sourceTokens: tokens(source) + 50, count: tokens))
    }

    func testASentenceInitialCapitalAndADayOrMonthAreNotNames() {
        let source = "User: Today I met Dana in May on Friday. Lovely weather!\nAssistant: Nice. Tell me more."
        XCTAssertEqual(CompactionJob.names(in: source), ["Dana"])
        XCTAssertEqual(CompactionJob.names(in: "Dana's dog Biscuit's toy"), ["Biscuit"], "the first word is a sentence start; a possessive is the name")
        XCTAssertNil(CompactionJob.check(.init(note: "Dana was met.", facts: []), source: source, sourceTokens: tokens(source) + 50, count: tokens))
        XCTAssertEqual(CompactionJob.check(.init(note: "Someone was met.", facts: []), source: source, sourceTokens: tokens(source) + 50, count: tokens), .nameNotInOutput)
    }

    func testLabelsMarkersClosingQuotesAndAbbreviationsAreNotNames() {
        XCTAssertEqual(CompactionJob.names(in: "Tool search_memory returned:\n[2026-12-02, user] My sister is Dana.\n- Apple pie"), ["Dana"])
        XCTAssertEqual(CompactionJob.names(in: "He said \"go.\u{201D} Then left (really.) Anyway we met Ann."), ["Ann"])
        XCTAssertEqual(CompactionJob.names(in: "1) Apple pie\nHmm \u{2026} Then Bob"), ["Bob"])
        XCTAssertEqual(CompactionJob.names(in: "We met on Dec 3 and Mon morning."), [])
    }

    func testCarriedKeepsTheNoteWithoutTheFactsThatFailTheNumberCheckElseTheExchangesOwnText() {
        let source = "User: Dana's locker is 4417 at Quillfeather.\nAssistant: Noted, thanks for telling me all of that today."
        let n = tokens(source)
        let kept = CompactionJob.carried(NoteOutput(text: "NOTE: Dana has locker 4417 at Quillfeather.\nFACTS:\n- locker 9999\n- Dana locker 4417", finished: true, tokens: nil), source: source, sourceTokens: n, count: tokens)
        XCTAssertEqual(kept, CompactionJob.Parsed(note: "Dana has locker 4417 at Quillfeather.", facts: ["Dana locker 4417"]))
        let bad = CompactionJob.carried(NoteOutput(text: "NOTE: Dana has locker 1234.\nFACTS:\n- none", finished: true, tokens: nil), source: source, sourceTokens: n, count: tokens)
        XCTAssertEqual(bad, CompactionJob.Parsed(note: source, facts: []))
        let noNote = CompactionJob.carried(NoteOutput(text: "nothing", finished: true, tokens: nil), source: source, sourceTokens: n, count: tokens)
        XCTAssertEqual(noNote.note, source)
    }

    func testTheNoteMustBeShorterThanItsSource() {
        let source = "User: hello there\nAssistant: hi"
        XCTAssertEqual(CompactionJob.check(.init(note: "a b c d e f g h", facts: []), source: source, sourceTokens: tokens(source), count: tokens), .notShorter)
        XCTAssertEqual(CompactionJob.check(.init(note: String(repeating: "word ", count: tokens(source)), facts: []), source: source, sourceTokens: tokens(source), count: tokens), .notShorter, "as many tokens as the source is not shorter")
        XCTAssertNil(CompactionJob.check(.init(note: "greeting", facts: []), source: source, sourceTokens: tokens(source), count: tokens))
    }

    // MARK: What is saved

    func testTheEntryCoversTheChunkAndEachFactKeepsItsSourceRow() {
        let ex = CompactionJob.exchanges(rows: [row(1, .user, "I like green tea"), row(2, .assistant, "Nice choice"), row(3, .user, "my name is Dana"), row(4, .assistant, "Hello Dana")], lastFinal: true)[0]
        let made = CompactionJob.entry(from: .init(note: "Likes green tea; the user is Dana.", facts: ["my name is Dana", "I like green tea"]), exchanges: ex, model: "m")
        XCTAssertEqual(made.entry.level, .note); XCTAssertEqual(made.entry.firstSeq, 1); XCTAssertEqual(made.entry.lastSeq, 4)
        XCTAssertEqual(made.entry.startTs, t0.addingTimeInterval(1)); XCTAssertEqual(made.entry.endTs, t0.addingTimeInterval(4))
        XCTAssertEqual(made.facts.map(\.sourceSeq), [3, 1])
        XCTAssertEqual(made.entry.model, "m")
    }

    // MARK: c

    func testCStartsAtOneExchangeAndRisesWithTheLargestSourceThatPassed() {
        var c = NoteChunkSize(learned: nil, calibrated: nil)
        XCTAssertNil(c.limit)
        c.accepted(sourceTokens: 80); c.accepted(sourceTokens: 50)
        XCTAssertEqual(c.limit, 80)
        XCTAssertEqual(NoteChunkSize(learned: nil, calibrated: 300).limit, 300, "a catalog model starts at its measurement")
        XCTAssertEqual(NoteChunkSize(learned: 400, calibrated: 300).limit, 400)
    }
}

private extension Result {
    var failureValue: Failure? { if case .failure(let e) = self { return e }; return nil }
}
