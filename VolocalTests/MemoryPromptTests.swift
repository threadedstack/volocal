import XCTest
@testable import Volocal

// target: sim (the prompt's memory block over an injected tokenizer and a provider with no model: no audio, thermal, lock or performance dependency)
/// The memory block in the prompts (context plan 4.2, 4.4): where it sits, how the window and the block settle, what a step moves, the cut order of the
/// fitter, the remote request, and the Auto-compact setting.
@MainActor
final class MemoryPromptTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var dirs: [URL] = []
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
    private static func count(_ s: String) -> Int { (s.utf8.count + 3) / 4 }

    /// `n` exchanges of `per` words per message, rows numbered from 1 (user 2i+1, reply 2i+2).
    private func conversation(_ n: Int, per: Int = 10) -> [ChatMessage] {
        var out: [ChatMessage] = []
        for i in 0..<n {
            let u = (0..<per).map { "u\(i)w\($0)" }.joined(separator: " ")
            let a = (0..<per).map { "a\(i)w\($0)" }.joined(separator: " ")
            out.append(ChatMessage(role: .user, content: u, seq: Int64(2 * i + 1)))
            out.append(ChatMessage(role: .assistant, content: a, seq: Int64(2 * i + 2)))
        }
        return out
    }
    private func note(_ first: Int64, _ last: Int64, _ text: String) -> MemoryEntry {
        MemoryEntry(id: UUID(), level: .note, startTs: t0.addingTimeInterval(Double(first)), endTs: t0.addingTimeInterval(Double(last)), firstSeq: first, lastSeq: last, text: text)
    }
    /// A note for each of the first `exchanges` exchanges of `conversation(...)`.
    private func notes(_ exchanges: Int) -> [MemoryEntry] {
        (0..<exchanges).map { note(Int64(2 * $0 + 1), Int64(2 * $0 + 2), "note \($0) about the exchange \($0)") }
    }
    private func provider(entries: [MemoryEntry] = [], facts: [MemoryFact] = [], enabled: Bool = true) -> LocalLlamaProvider {
        let p = LocalLlamaProvider()
        let m = MemoryContext(store: nil)
        m.set(entries: entries, facts: facts)
        m.autoCompact = { enabled }
        p.memory = m
        return p
    }
    private func counts(_ c: [ChatMessage]) -> [Int] { c.map { words($0.content) } }

    // MARK: Where the block sits, and that without one the prompt is main's

    private func assemble(_ conv: [ChatMessage], memory: String = "", rules: [String] = [], room: Int = 1_000_000, limit: Int = 1_000_000) async -> LocalLlamaProvider.Assembled {
        let composed = PromptComposer.compose()
        return await LocalLlamaProvider.assemble(
            conversation: conv, counts: conv.map { Self.count($0.content) }, hint: 0, room: room, persona: composed.persona, rules: rules, memory: memory, protectedSuffix: composed.suffix,
            renderTools: [], tooling: nil, template: ChatTemplates.qwen3, thinking: .off, onWindow: { _, _ in }, reserve: { 20 }, imageTokens: { _ in 0 },
            fit: { input, reserve in PromptFitter.fit(input, budget: max(8, limit + 20 - reserve), count: Self.count) }, limit: limit, promptTokens: { Self.count($0) })
    }

    func testTheBlockFollowsThePersonaAndTheRulesAndPrecedesTheMoodInstruction() async {
        let conv = conversation(2) + [ChatMessage(role: .user, content: "hello again")]
        let block = MemoryBlock(entries: [note(1, 2, "an old note")], timeZone: TimeZone(identifier: "UTC")!)
        let plain = await assemble(conv, rules: ["Always be brief."])
        let with = await assemble(conv, memory: block.part, rules: ["Always be brief."])
        let composed = PromptComposer.compose()
        XCTAssertEqual(plain.rendered[0].content, composed.persona + PromptComposer.separator + RulesBlock.render(["Always be brief."]) + composed.suffix)
        XCTAssertEqual(with.rendered[0].content, composed.persona + PromptComposer.separator + RulesBlock.render(["Always be brief."]) + block.part + composed.suffix)
        XCTAssertTrue(with.rendered[0].content.hasSuffix(MoodPrompt.instruction()), "the mood instruction is still last")
        XCTAssertEqual(with.rendered.dropFirst().map(\.content), plain.rendered.dropFirst().map(\.content), "the turns are the same")
    }

    func testWithNoMemoryThePromptIsByteIdenticalToOneBuiltWithoutTheFeature() async {
        let conv = conversation(3) + [ChatMessage(role: .user, content: "newest")]
        let a = await assemble(conv), b = await assemble(conv, memory: MemoryBlock.empty.part)
        XCTAssertEqual(a.prompt, b.prompt)
        XCTAssertEqual(a.rendered, b.rendered)
        XCTAssertEqual(MemoryBlock.empty.part, "")
    }

    // MARK: The fitter's cut order

    func testTheFitterCutsOldestExchangesFirstThenOldestMemoryLinesThenNeverTheInstruction() {
        let composed = PromptComposer.compose()
        let entries = (0..<4).map { note(Int64($0 + 1), Int64($0 + 1), "memory line number \($0) of the notes") }
        let block = MemoryBlock(entries: entries, facts: [MemoryFact(id: UUID(), text: "a known fact", sourceSeq: 1, ts: t0)], timeZone: TimeZone(identifier: "UTC")!)
        let conv = conversation(6, per: 6) + [ChatMessage(role: .user, content: "the newest question here")]
        func fit(budget: Int) -> PromptFitter.Output {
            PromptFitter.fit(ChatTemplates.qwen3.fitInput(persona: composed.persona, memory: block.part, protectedSuffix: composed.suffix, history: conv, thinking: .off), budget: budget, count: Self.count)
        }
        let roomy = fit(budget: 100_000)
        XCTAssertEqual(roomy.droppedTurns, 0); XCTAssertEqual(roomy.memory, block.part)
        let whole = Self.count(roomy.prompt)
        // A little short: only exchanges go.
        let a = fit(budget: whole - 20)
        XCTAssertGreaterThan(a.droppedTurns, 0); XCTAssertEqual(a.memory, block.part, "the memory block is kept while exchanges can go")
        // With only the newest turn left and still over: the memory block gives up its oldest lines, oldest summaries and notes first.
        let newestAlone = fit(budget: 1).droppedTurns
        XCTAssertEqual(newestAlone, conv.count - 1)
        let b = fit(budget: Self.count(roomy.persona + roomy.suffix) + 40)
        XCTAssertTrue(b.memory.count < block.part.count)
        if !b.memory.isEmpty {
            XCTAssertFalse(b.memory.contains("number 0"), "the oldest line went first")
            XCTAssertTrue(b.memory.contains("- a known fact") || b.memory.contains("number 3"), "the newest stay")
        }
        XCTAssertTrue(b.suffix == composed.suffix && !b.suffixTruncated, "the mood instruction is never cut")
        XCTAssertFalse(b.personaTruncated, "the persona is cut after the memory block")
    }

    // MARK: The window and the block settle together

    private func settle(_ p: LocalLlamaProvider, _ conv: [ChatMessage], hint: Int = 0, roomBase: Int, snapshot: MemoryPart? = nil) -> (start: Int, part: MemoryPart) {
        let newest = conv.lastIndex(where: { $0.role == .user }).map { counts(conv)[$0...].reduce(0, +) } ?? 0
        return p.settleMemory(conversation: conv, counts: counts(conv), hint: hint, protectFrom: nil, roomBase: roomBase, newest: newest, snapshot: snapshot,
                              cost: { [self] in words($0) })
    }

    func testTheShownNotesEndBeforeTheFirstVerbatimExchangeAndTheWindowPlusTheBlockFitTheRoom() {
        let conv = conversation(20) + [ChatMessage(role: .user, content: "newest question", seq: 41)]
        let p = provider(entries: notes(20))
        for room in stride(from: 100, through: 700, by: 60) {
            let s = settle(p, conv, roomBase: room)
            let first = conv[s.start].seq!
            XCTAssertEqual(s.part.firstVerbatimSeq, first)
            for e in s.part.block.entries { XCTAssertLessThan(e.lastSeq, first, "room \(room): a note and the turns it covers are never together") }
            XCTAssertLessThanOrEqual(counts(conv)[s.start...].reduce(0, +) + s.part.tokens, max(room, counts(conv).last! * 2), "room \(room)")
            XCTAssertEqual(s.part.tokens, s.part.block.isEmpty ? 0 : words(s.part.block.text))
        }
    }

    func testANewestUserMessageWithNoRowYetShowsTheBlockTheSavedTurnWillShow() {
        let p = provider(entries: notes(20))
        let unsaved = settle(p, [ChatMessage(role: .user, content: "frames")], roomBase: 400)
        let saved = settle(p, [ChatMessage(role: .user, content: "what color", seq: 41)], roomBase: 400)
        XCTAssertFalse(unsaved.part.block.isEmpty, "the pre-decode's system block carries the notes")
        XCTAssertEqual(unsaved.part.block, saved.part.block, "so the state it leaves is a prefix of the turn's prompt")
    }

    func testAMoreRoomyWindowStartsEarlierAndShowsFewerNotes() {
        let conv = conversation(20) + [ChatMessage(role: .user, content: "newest question", seq: 41)]
        let p = provider(entries: notes(20))
        let small = settle(p, conv, roomBase: 150), large = settle(p, conv, roomBase: 500)
        XCTAssertGreaterThan(small.start, large.start)
        XCTAssertGreaterThan(small.part.block.entries.count, large.part.block.entries.count)
    }

    func testTheBlockIsCutByTheOrderOfTheMemoryWhenTheNewestExchangeWouldNotFit() {
        let conv = conversation(20) + [ChatMessage(role: .user, content: "newest question", seq: 41)]
        let p = provider(entries: notes(20))
        let newest = counts(conv).suffix(1).reduce(0, +)
        let s = settle(p, conv, roomBase: newest + 12)   // after the newest exchange, 12 tokens remain for the block
        XCTAssertLessThanOrEqual(s.part.tokens, 12)
        XCTAssertEqual(s.part.block.entries.last?.text, "note 19 about the exchange 19", "the newest notes before the cut stay")
        XCTAssertGreaterThan(s.part.block.cutEntries, 0)
    }

    func testThePartTheLastPromptCarriedIsKeptWhileTheWindowsFirstExchangeIsTheSameOne() {
        let conv = conversation(20) + [ChatMessage(role: .user, content: "newest question", seq: 41)]
        let p = provider(entries: notes(20))
        let first = settle(p, conv, roomBase: 300)
        // A note arrives for an exchange before the window: the prompt does not change until a step.
        p.memory?.set(entries: notes(20) + [note(100, 101, "a late note")], facts: [MemoryFact(id: UUID(), text: "late fact", sourceSeq: 1, ts: t0)])
        let again = settle(p, conv, hint: first.start, roomBase: 300, snapshot: first.part)
        XCTAssertEqual(again.part, first.part)
        XCTAssertEqual(again.start, first.start)
        // Without the snapshot (a lost sequence, a step) it is read from what is saved now.
        XCTAssertTrue(settle(p, conv, hint: first.start, roomBase: 300).part.block.facts.map(\.text).contains("late fact"))
    }

    func testWithAutoCompactOffThereIsNoBlockAndTheWindowIsTheRoomsAlone() {
        let conv = conversation(20) + [ChatMessage(role: .user, content: "newest question", seq: 41)]
        let off = provider(entries: notes(20), enabled: false)
        let s = settle(off, conv, roomBase: 300)
        XCTAssertEqual(s.part, .empty)
        XCTAssertEqual(s.start, HistoryWindow.start(roles: conv.map(\.role), tokens: counts(conv), room: 300))
        let none = settle(provider(), conv, roomBase: 300)
        XCTAssertTrue(none.part.block.isEmpty); XCTAssertEqual(none.part.tokens, 0, "nothing saved: nothing shown")
        XCTAssertEqual(none.start, s.start)
    }

    func testARowlessMessageHasNoBlock() {
        var conv = conversation(5)
        for i in conv.indices { conv[i].seq = nil }
        let p = provider(entries: notes(5))
        XCTAssertEqual(settle(p, conv + [ChatMessage(role: .user, content: "q")], roomBase: 100).part, .empty)
    }

    // MARK: A step moves every covered exchange; the lost sequence reads the step-form prompt

    func testWhenTheCellsAreLostEveryCoveredExchangeLeavesAndTheNewestStays() {
        let conv = conversation(10) + [ChatMessage(role: .user, content: "newest", seq: 21)]
        XCTAssertEqual(provider(entries: notes(4)).stepFormStart(conversation: conv, from: 0), 8, "the first four exchanges have notes")
        XCTAssertEqual(provider(entries: notes(4)).stepFormStart(conversation: conv, from: 4), 8, "from where the window starts")
        XCTAssertEqual(provider(entries: notes(10)).stepFormStart(conversation: conv, from: 0), 20, "the newest exchange stays even when every one has a note")
        XCTAssertEqual(provider(entries: []).stepFormStart(conversation: conv, from: 0), 0, "no note: the fitter's cut applies as on main")
        XCTAssertEqual(provider(entries: notes(4), enabled: false).stepFormStart(conversation: conv, from: 0), 0, "Auto-compact off: no step-form prompt")
    }

    func testTheStepArithmeticMovesTheCoveredExchangesOnARebuildAndTheFewestInPlace() {
        let exchanges = Array(repeating: 200, count: 12)
        let m = StepMeasurements(exchange: 200, readSpeed: 400, breakSeconds: 8)
        let rebuild = CompactionStep.plan(path: .sharedCells, free: 500, fixed: 600, exchanges: exchanges, notes: [90] + Array(repeating: 0, count: 4), m)
        XCTAssertEqual(rebuild.leaving, 5, "every covered exchange leaves")
        XCTAssertEqual(rebuild.build, 600 + 90 + 7 * 200, "B: the fixed terms, the memory block as it will be, the uncovered exchanges")
        let inPlace = CompactionStep.plan(path: .inPlace, free: 100, fixed: 600, exchanges: exchanges, notes: [90, 0, 0, 0, 0], m)
        XCTAssertEqual(inPlace.leaving, 1, "in place only the fewest oldest exchanges that give room leave")
        let remote = CompactionStep.plan(path: .remote, free: 150, fixed: 600, exchanges: exchanges, notes: [90, 0, 0], m)
        XCTAssertTrue(remote.due); XCTAssertEqual(remote.leaving, 3); XCTAssertEqual(remote.build, 0)
        let none = CompactionStep.plan(path: .remote, free: 150, fixed: 600, exchanges: exchanges, notes: [], m)
        XCTAssertEqual(none.leaving, 0, "no note ready: nothing is moved on the remote path either")
    }

    func testAnEntryWrittenAfterThePromptWasBuiltIsSeenAsStaleOnlyWhenItHasAPlaceInIt() {
        let conv = conversation(10) + [ChatMessage(role: .user, content: "newest", seq: 21)]
        let base = notes(3)
        let p = provider(entries: base)
        let s = settle(p, conv, hint: 8, roomBase: 100_000)
        p.memoryPart = s.part
        let terms = (system: 0, rules: 0, tools: 0, reply: 0, template: 0)
        XCTAssertFalse(p.memoryIsStale(conversation: conv, start: 8, window: 100_000, newest: 20, terms: terms))
        p.memory?.set(entries: base + [note(7, 8, "the exchange that has just left")], facts: [])
        XCTAssertTrue(p.memoryIsStale(conversation: conv, start: 8, window: 100_000, newest: 20, terms: terms))
        p.memory?.set(entries: base + [note(19, 20, "reaches into the window")], facts: [])
        XCTAssertFalse(p.memoryIsStale(conversation: conv, start: 8, window: 100_000, newest: 20, terms: terms), "a note of verbatim exchanges has no place in it")
    }

    // MARK: The remote request

    func testTheRemoteRequestCarriesTheBlockBeforeTheInstructionAndMovesEveryCoveredExchangeAtOnce() async {
        let m = LLMManager()
        m.local.memory = { let c = MemoryContext(store: nil); c.set(entries: [note(1, 6, "the first three exchanges")], facts: []); return c }()
        let line = String(repeating: "x", count: 100)
        func exchange(_ i: Int) -> [ChatMessage] {
            let user = ChatMessage(role: .user, content: line, seq: Int64(2 * i + 1))
            let reply = ChatMessage(role: .assistant, content: line, seq: Int64(2 * i + 2))
            return [user, reply]
        }
        let system = ChatMessage(role: .system, content: "sys")
        let terms = await m.local.budgetSnapshot(window: 1_000_000).budget
        let fixed = terms.system + terms.rules + terms.tools + terms.reply
        // Six exchanges and the newest message hold 1300 of a window with 1350 after the fixed terms: a step is due, and the three covered exchanges leave.
        m.local.contextParams.nCtx = fixed + 1350
        var history: [ChatMessage] = []
        for i in 0..<6 { history += exchange(i) }
        history.append(ChatMessage(role: .user, content: line, seq: 13))
        let sent = await m.cutForRemote([system] + history)
        XCTAssertEqual(m.remoteCut.start, 6, "the three covered exchanges left together, not the fewest")
        XCTAssertEqual(sent.count, 1 + history.count - 6)
        XCTAssertTrue(sent[0].content.hasPrefix("sys"))
        XCTAssertTrue(sent[0].content.contains("Earlier:\n[") && sent[0].content.contains("] the first three exchanges"))
        XCTAssertEqual(m.remoteCut.memory?.block.entries.count, 1)
        // With room, the next request keeps the cut and the system block byte for byte: the server's prefix cache holds.
        m.local.contextParams.nCtx = fixed + 5000
        var more = Array(history.dropLast())
        more.append(ChatMessage(role: .assistant, content: line, seq: 14))
        more.append(ChatMessage(role: .user, content: line, seq: 15))
        let again = await m.cutForRemote([system] + more)
        XCTAssertEqual(m.remoteCut.start, 6)
        XCTAssertEqual(again[0].content, sent[0].content)
        XCTAssertEqual(Array(again.dropFirst().prefix(sent.count - 2)).map(\.content), Array(sent.dropFirst().dropLast()).map(\.content))
    }

    /// c04-lookup-remote: recall ran against the rows the LAST request's block covered (every note), so on the request whose step cut that block it found
    /// nothing (rowsSearched 0) and the fact was in neither the block nor recall. The block that matters is the one the next request carries.
    func testARowCutFromTheBlockByTheNextRequestIsEligibleForThatRequestsSearch() async {
        let m = LLMManager()
        m.local.memory = { let c = MemoryContext(store: nil); c.set(entries: [note(1, 6, "the first three exchanges")], facts: []); return c }()
        let line = String(repeating: "x", count: 100)
        var history: [ChatMessage] = []
        for i in 0..<6 {
            history.append(ChatMessage(role: .user, content: line, seq: Int64(2 * i + 1)))
            history.append(ChatMessage(role: .assistant, content: line, seq: Int64(2 * i + 2)))
        }
        history.append(ChatMessage(role: .user, content: line, seq: 13))
        let system = ChatMessage(role: .system, content: "sys")
        let terms = await m.local.budgetSnapshot(window: 1_000_000).budget
        let fixed = terms.system + terms.rules + terms.tools + terms.reply
        m.local.contextParams.nCtx = fixed + 1350
        _ = await m.cutForRemote([system] + history)   // the step: the note is shown, rows 1...6 are in the prompt as it
        XCTAssertTrue(MemoryShown(parts: [m.remoteCut.memory].compactMap { $0 }).ranges.contains { $0.contains(3) }, "the last request shows the note")
        let before = m.remoteCut.memory, start = m.remoteCut.start
        // The next request has no room for the block: it cuts the note.
        m.local.contextParams.nCtx = fixed + 1
        let next = await m.nextRemoteMemory([system] + history + [ChatMessage(role: .assistant, content: line, seq: 14), ChatMessage(role: .user, content: line, seq: 15)])
        XCTAssertEqual(next?.block.entries.count ?? 0, 0, "the next request cuts the note")
        XCTAssertFalse(MemoryShown(parts: [next].compactMap { $0 }).ranges.contains { $0.contains(3) }, "so its rows are findable for that request")
        XCTAssertEqual(m.remoteCut.memory, before, "looking does not change what the last request carried")
        XCTAssertEqual(m.remoteCut.start, start)
    }

    func testTheRemoteRequestCarriesNoBlockWithAutoCompactOff() async {
        let m = LLMManager()
        let c = MemoryContext(store: nil)
        c.set(entries: [note(1, 6, "the first three exchanges")], facts: [])
        c.autoCompact = { false }
        m.local.memory = c
        let line = String(repeating: "x", count: 100)
        var history: [ChatMessage] = []
        for i in 0..<6 {
            history.append(ChatMessage(role: .user, content: line, seq: Int64(2 * i + 1)))
            history.append(ChatMessage(role: .assistant, content: line, seq: Int64(2 * i + 2)))
        }
        history.append(ChatMessage(role: .user, content: line, seq: 13))
        let terms = await m.local.budgetSnapshot(window: 1_000_000).budget
        m.local.contextParams.nCtx = terms.system + terms.rules + terms.tools + terms.reply + 1350
        let sent = await m.cutForRemote([ChatMessage(role: .system, content: "sys")] + history)
        XCTAssertEqual(sent[0].content, "sys")
        XCTAssertNil(m.remoteCut.memory)
    }

    // MARK: What the search leaves out is what the prompt shows

    func testTheRowsTheLocalPromptsBlockShowsAreWhatTheSearchLeavesOut() {
        let p = VoicePipeline()
        let block = MemoryBlock(entries: [note(5, 8, "shown note")], facts: [MemoryFact(id: UUID(), text: "f", sourceSeq: 2, ts: t0)])
        p.llmManager.local.memoryPart = MemoryPart(firstVerbatimSeq: 9, block: block, tokens: 7)
        XCTAssertEqual(p.memoryShownRows(), [5...8, 2...2])
        XCTAssertTrue(p.searchExclusions.contains(5...8))
        XCTAssertEqual(p.llmManager.shownMemory().entrySpans, [5...8])
        p.llmManager.local.memoryPart = nil
        XCTAssertTrue(p.memoryShownRows().isEmpty)
    }

    // MARK: Auto-compact, stored per model

    func testAutoCompactIsOnByDefaultStoredPerModelAndSetByKey() throws {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("autocompact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        let svc = "com.threadedstack.volocal.tests.\(UUID().uuidString)"
        defer { try? Keychain(service: svc).delete(account: SettingsStore.accountAPIKey) }
        let s = SettingsStore(fileURL: d.appendingPathComponent("settings.json"), keychain: Keychain(service: svc))
        XCTAssertTrue(s.autoCompact(forModelID: "a.gguf"))
        s.setAutoCompact(false, forModelID: "a.gguf")
        XCTAssertFalse(s.autoCompact(forModelID: "a.gguf")); XCTAssertTrue(s.autoCompact(forModelID: "b.gguf"))
        let reopened = SettingsStore(fileURL: d.appendingPathComponent("settings.json"), keychain: Keychain(service: svc))
        XCTAssertFalse(reopened.autoCompact(forModelID: "a.gguf"), "it survives a restart")
        try reopened.set(key: "autoCompactByModelID.a.gguf", value: true)
        XCTAssertTrue(reopened.autoCompact(forModelID: "a.gguf"))
        XCTAssertTrue(SettingsStore.keys.contains("autoCompactByModelID.<id>"))
    }
}
