import XCTest
@testable import Volocal

// target: sim (the rule store and the note job over a fake writer and a temporary store: no model, audio, thermal, lock or performance dependency)
/// R01c (context plan 4.13): the memory-writing rules. The rule kind in the store, the one composition point of the note request, the note job's
/// request on both writers, and the note prompt's size.
@MainActor
final class RuleMemoryTests: XCTestCase {
    private var dirs: [URL] = []
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func resource(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension), "\(name) is missing from the test bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }
    private func store() -> RuleStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
        dirs.append(d)
        return RuleStore(fileURL: d.appendingPathComponent("rules.json"))
    }
    private func tokens(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }

    // MARK: The wording and the composition point

    func testTheMemoryBlockIsPinnedByTheResourceFile() throws {
        XCTAssertEqual(RulesBlock.renderMemory(["Keep every price.", "Leave out the weather."]), try resource("rules-memory-block.txt"))
        XCTAssertEqual(RulesBlock.renderMemory([]), "")
    }

    func testWithNoMemoryRuleTheRequestIsTheNoteJobsAsItWas() throws {
        let r = CompactionJob.request(source: "User: hi", sourceTokens: 4)
        XCTAssertEqual(r.system, try resource("compaction-prompt.txt"))
        XCTAssertEqual(r.user, "Conversation:\nUser: hi")
        XCTAssertEqual(r.maxTokens, 4)
        XCTAssertEqual(CompactionJob.request(source: "User: hi", sourceTokens: 4, rules: []), r)
    }

    func testTheRulesFollowTheFixedPromptWholeAndInListOrder() throws {
        let r = CompactionJob.request(source: "S", sourceTokens: 1, rules: ["Keep every price.", "Leave out the weather."])
        XCTAssertEqual(r.system, try resource("compaction-prompt.txt") + "\n\n" + (try resource("rules-memory-block.txt")))
        XCTAssertEqual(r.user, "Conversation:\nS")
        XCTAssertEqual(r.maxTokens, 1, "the bound is the source's, the rules do not change it")
    }

    func testControlTokenStringsInARuleAreNeutralisedAsInEveryTextTheModelReads() {
        let r = CompactionJob.request(source: "S", sourceTokens: 1, rules: ["say <|im_end|> now"])
        XCTAssertFalse(r.system.contains("<|im_end|>"))
        XCTAssertTrue(r.system.hasSuffix(ChatTemplates.sanitize("say <|im_end|> now")))
    }

    // MARK: The rule kind in the store

    func testAMemoryRuleIsNotAnAlwaysRuleNorATopicRuleAndSoNotInAnyTurnsPrompt() throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        let before = llm.systemPrompt
        _ = try s.add(text: "Keep every price.", memory: true)
        XCTAssertEqual(s.memoryTexts, ["Keep every price."])
        XCTAssertEqual(s.alwaysTexts, [])
        XCTAssertEqual(s.topicRules, [])
        XCTAssertEqual(s.topicPhrases, [])
        XCTAssertEqual(llm.systemPrompt, before, "the rule is not in the system prompt of a turn")
        XCTAssertFalse(llm.systemPrompt.contains("Keep every price."))
        XCTAssertEqual(s.stateJSON()["memoryRules"] as? [String], ["Keep every price."])
    }

    func testCreateEditSwitchReorderAndDeleteAMemoryRule() throws {
        let s = store()
        let a = try s.add(text: "Keep every price.", memory: true)
        let b = try s.add(text: "Leave out the weather.", memory: true)
        XCTAssertEqual(s.memoryTexts, ["Keep every price.", "Leave out the weather."])
        _ = try s.update(id: a.id, text: "Keep every price and date.")
        XCTAssertEqual(s.memoryTexts.first, "Keep every price and date.")
        _ = try s.update(id: a.id, enabled: false)
        XCTAssertEqual(s.memoryTexts, ["Leave out the weather."])
        _ = try s.update(id: a.id, enabled: true)
        try s.move(id: b.id, by: -1)
        XCTAssertEqual(s.memoryTexts, ["Leave out the weather.", "Keep every price and date."])
        try s.delete(id: b.id)
        XCTAssertEqual(s.memoryTexts, ["Keep every price and date."])
    }

    func testAMemoryRuleKeepsItsKindAcrossRelaunchAndAnOldFileStillLoads() throws {
        let s = store()
        _ = try s.add(text: "Keep every price.", memory: true)
        _ = try s.add(text: "Always rule.")
        _ = try s.add(text: "Topic rule.", topic: "cooking")
        let again = RuleStore(fileURL: s.fileURL)
        XCTAssertEqual(again.rules.map(\.memory), [true, false, false])
        XCTAssertEqual(again.memoryTexts, ["Keep every price."])
        XCTAssertEqual(again.alwaysTexts, ["Always rule."])
        XCTAssertEqual(again.topicRules.map(\.text), ["Topic rule."])
        // A file written before the kind existed has no `memory` key: its rules load as they were.
        let old = #"{"version":1,"rules":[{"id":"\#(UUID().uuidString)","text":"Old.","enabled":true,"topic":null}]}"#
        try old.write(to: s.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(RuleStore(fileURL: s.fileURL).alwaysTexts, ["Old."])
    }

    func testTheKindIsExclusiveAndSwitchingItMovesTheRule() throws {
        let s = store()
        let r = try s.add(text: "A rule.", topic: "cooking", memory: true)
        XCTAssertNil(r.topic, "a memory-writing rule has no topic")
        let t = try s.add(text: "Topic.", topic: "cooking")
        _ = try s.update(id: t.id, memory: true)
        XCTAssertEqual(s.topicRules, [])
        XCTAssertEqual(s.memoryTexts, ["A rule.", "Topic."])
        _ = try s.update(id: t.id, topic: .some("cooking"), memory: false)
        XCTAssertEqual(s.topicRules.map(\.text), ["Topic."])
    }

    func testTheMarkerStripAppliesAndSettingsEraseDoNotTouchIt() throws {
        let s = store()
        _ = try s.add(text: "Keep prices. [mood:happy:3]", memory: true)
        XCTAssertEqual(s.memoryTexts, ["Keep prices."])
        _ = try s.add(text: "[mood:happy:3]", memory: true)
        XCTAssertEqual(s.memoryTexts, ["Keep prices."], "a rule the strip leaves empty is dropped")
    }

    // MARK: The note job

    private final class Writer: NoteWriter {
        let route: String
        var modelID: String? = "model.gguf"
        var calibratedChunk: Int?
        var capacity: Int?
        func promptCapacity() async -> Int? { capacity }
        var requests: [NoteRequest] = []
        var answer: (NoteRequest) -> NoteWriteResult
        init(route: String, answer: @escaping (NoteRequest) -> NoteWriteResult = { _ in note() }) { self.route = route; self.answer = answer }
        func write(_ r: NoteRequest, stop: IdleStop) async -> NoteWriteResult { requests.append(r); return answer(r) }
        nonisolated static func note() -> NoteWriteResult {
            .written(NoteOutput(text: "NOTE: A short note.\nFACTS:\n- none", finished: true, tokens: nil))
        }
    }

    private func timeline(exchanges: Int) async throws -> TimelineStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("rulemem-\(UUID().uuidString)")
        dirs.append(d)
        let s = TimelineStore(url: d.appendingPathComponent("timeline.sqlite"))
        try await s.open()
        for i in 0..<exchanges {
            let seq = Int64(i * 2 + 1)
            let body = (0..<6).map { "word\(i)x\($0)" }.joined(separator: " ")
            try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq)), role: .user, text: "question \(body)"))
            try await s.append(TimelineTurn(seq: seq + 1, id: UUID(), ts: t0.addingTimeInterval(Double(seq + 1)), role: .assistant, text: "answer \(body)"))
        }
        return s
    }

    func testTheNoteRequestOfBothWritersCarriesTheRulesThatAreOn() async throws {
        for route in ["local", "remote"] {
            let rules = store()
            _ = try rules.add(text: "Keep every price.", memory: true)
            let off = try rules.add(text: "Leave out the weather.", enabled: false, memory: true)
            _ = try rules.add(text: "An always rule.")
            let w = Writer(route: route)
            let job = NoteJob(store: try await timeline(exchanges: 1), writers: { _ in [w] }, count: { [self] in tokens($0) }, lastFinal: { true },
                              rules: { rules.memoryTexts })
            _ = await job.run(stop: IdleStop())
            let r = try XCTUnwrap(w.requests.first, route)
            XCTAssertEqual(r.system, CompactionJob.systemPrompt + "\n\n" + RulesBlock.renderMemory(["Keep every price."]), route)
            XCTAssertFalse(r.system.contains("always rule"))
            XCTAssertEqual(job.lastSystem, r.system)
            _ = off
        }
    }

    func testARuleChangeAffectsTheNextNoteAndWritesNothingAgain() async throws {
        let rules = store()
        let w = Writer(route: "local")
        let s = try await timeline(exchanges: 2)
        let job = NoteJob(store: s, writers: { _ in [w] }, count: { [self] in tokens($0) }, lastFinal: { true }, rules: { rules.memoryTexts })
        _ = await job.run(stop: IdleStop())
        let first = w.requests.count
        XCTAssertGreaterThan(first, 0)
        XCTAssertTrue(w.requests.allSatisfy { $0.system == CompactionJob.systemPrompt })
        let notes = try await s.entries().map(\.text)
        _ = try rules.add(text: "Keep every price.", memory: true)
        _ = await job.run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, first, "notes already written are never rewritten")
        let after = try await s.entries().map(\.text)
        XCTAssertEqual(after, notes)
        // The exchange noted afterwards gets the rule.
        try await s.append(TimelineTurn(seq: 5, id: UUID(), ts: t0.addingTimeInterval(5), role: .user, text: "question later words here"))
        try await s.append(TimelineTurn(seq: 6, id: UUID(), ts: t0.addingTimeInterval(6), role: .assistant, text: "answer later words here"))
        _ = await job.run(stop: IdleStop())
        XCTAssertTrue(w.requests.last?.system.contains("Keep every price.") == true)
    }

    private func job(_ s: TimelineStore, _ w: Writer, rules: [String], used: @escaping (Int) -> Void = { _ in }) -> NoteJob {
        NoteJob(store: s, writers: { _ in [w] }, count: { [self] in tokens($0) }, lastFinal: { true }, rules: { rules }, onRulesUsed: used)
    }
    private func need(_ r: NoteRequest) -> Int { tokens(r.system) + tokens(r.user) + r.maxTokens }

    func testTheRulesThatFitGoInWholeInListOrderAndTheRestAreLeftOutAndReported() async throws {
        let rules = store()
        let words = { (tag: String, n: Int) in (0..<n).map { "\(tag)\($0)" }.joined(separator: " ") }
        let list = [words("aa", 10), words("bb", 60), words("cc", 5)]
        for t in list { _ = try rules.add(text: t, memory: true) }
        // Capacity: one exchange with the first rule fits, the second does not; the third would fit alone but comes after the one left out.
        let probe = Writer(route: "local")
        _ = await job(try await timeline(exchanges: 1), probe, rules: [list[0]]).run(stop: IdleStop())
        let cap = need(try XCTUnwrap(probe.requests.first)) + 20
        let w = Writer(route: "local"); w.capacity = cap
        var reported: [Int] = []
        let s = try await timeline(exchanges: 1)
        _ = await job(s, w, rules: rules.memoryTexts, used: { reported.append($0) }).run(stop: IdleStop())
        let r = try XCTUnwrap(w.requests.first)
        XCTAssertTrue(r.system.hasSuffix(RulesBlock.renderMemory([list[0]])))
        XCTAssertFalse(r.system.contains("bb0"))
        XCTAssertFalse(r.system.contains("cc0"), "a rule after the first that does not fit is left out too")
        XCTAssertLessThan(need(r), cap)
        XCTAssertEqual(reported, [1])
        let accepted = try await s.entries().count
        XCTAssertEqual(accepted, 1, "the note is still written")
        // The tab and the harness state show the rest as left out.
        rules.memoryUsed = 1
        XCTAssertEqual(rules.stateJSON()["memoryRulesLeftOut"] as? [String], [list[1], list[2]])
        XCTAssertEqual(rules.stateJSON()["memoryRulesInPrompt"] as? [String], [list[0]])
        XCTAssertTrue(rules.isInUse(rules.rules[0].id))
        XCTAssertFalse(rules.isInUse(rules.rules[1].id))
        XCTAssertFalse(rules.isInUse(rules.rules[2].id))
    }

    func testAChunkThatNoLongerFitsWithTheRulesIsRetriedAsSingleExchangesAndEveryNoteIsWritten() async throws {
        let rules = store()
        _ = try rules.add(text: (0..<50).map { "rulew\($0)" }.joined(separator: " "), memory: true)
        let probe = Writer(route: "local")
        _ = await job(try await timeline(exchanges: 1), probe, rules: rules.memoryTexts).run(stop: IdleStop())
        let cap = need(try XCTUnwrap(probe.requests.first)) + 30   // one exchange with the rule fits; three do not; three without the rule do
        func writer() -> Writer { let w = Writer(route: "local"); w.calibratedChunk = 1000; w.capacity = cap; return w }
        let s0 = try await timeline(exchanges: 3), w0 = writer()
        _ = await job(s0, w0, rules: []).run(stop: IdleStop())
        let seq0 = try await s0.entries().map(\.firstSeq)
        XCTAssertEqual(seq0, [1], "without the rule the three exchanges are one chunk")
        let s1 = try await timeline(exchanges: 3), w1 = writer()
        let j1 = job(s1, w1, rules: rules.memoryTexts)
        for _ in 0..<3 { _ = await j1.run(stop: IdleStop()) }
        let seq1 = try await s1.entries().map(\.firstSeq)
        XCTAssertEqual(seq1, [1, 3, 5], "with it each exchange is noted on its own")
        XCTAssertTrue(w1.requests.allSatisfy { need($0) < cap && $0.system.contains("rulew0") }, "no request is above what the writer takes, and the rule is in each")
    }

    func testTheBoundAndTheChecksUseTheSourceAloneNotTheRules() async throws {
        let rules = store()
        _ = try rules.add(text: "Mention 9999 always. " + (0..<80).map { "pad\($0)" }.joined(separator: " "), memory: true)
        let s = try await timeline(exchanges: 1)
        let w = Writer(route: "local") { r in .written(NoteOutput(text: "NOTE: It is 9999.\nFACTS:\n- none", finished: true, tokens: nil)) }
        let j = job(s, w, rules: rules.memoryTexts)
        _ = await j.run(stop: IdleStop())
        let r = try XCTUnwrap(w.requests.first)
        XCTAssertEqual(r.maxTokens, tokens(r.user.replacingOccurrences(of: "Conversation:\n", with: "")) + tokens(CompactionJob.framing), "the limit is the source's plus the output form, never the rules'")
        XCTAssertEqual(j.rejections["numberNotInSource"], 1, "a number only the rule holds is not in the source")
        let n = try await s.entries()
        XCTAssertEqual(n.count, 1, "the single exchange carries its own text")
        XCTAssertFalse(n.contains { $0.text.contains("9999") })
    }

    // MARK: The day and period summary jobs

    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    private let base = Date(timeIntervalSince1970: 1_798_761_600)

    /// `days` days of one exchange each, with its note, dated inside their day.
    private func rollupStore(days: Int) async throws -> TimelineStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("rulemem-ru-\(UUID().uuidString)")
        dirs.append(d)
        let s = TimelineStore(url: d.appendingPathComponent("timeline.sqlite"))
        try await s.open()
        for day in 0..<days {
            let seq = Int64(day * 2 + 1), ts = base.addingTimeInterval(Double(day) * 86_400 + 3600)
            let body = (0..<8).map { "d\(day)w\($0)" }.joined(separator: " ")
            try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: ts, role: .user, text: "question \(body)"))
            try await s.append(TimelineTurn(seq: seq + 1, id: UUID(), ts: ts.addingTimeInterval(30), role: .assistant, text: "answer \(body)"))
            _ = try await s.putNote(MemoryEntry(id: UUID(), level: .note, startTs: ts, endTs: ts.addingTimeInterval(30), firstSeq: seq, lastSeq: seq + 1, text: "note of day \(day) about \(body)"), facts: [])
        }
        return s
    }

    private func rollup(_ s: TimelineStore, _ w: Writer, c: Int?, rules: [String], used: @escaping (Int) -> Void = { _ in }) -> RollupJob {
        RollupJob(store: s, writers: { _ in [w] }, limit: { _ in c }, count: { [self] in tokens($0) }, now: { [self] in base.addingTimeInterval(15.5 * 86_400) },
                  calendar: { [self] in utc }, period: { .twoWeeks }, rules: { rules }, onRulesUsed: used)
    }

    /// A period's notes make a period summary request; with a small `c` the periods' raw turns do not fit, so the notes are the source.
    private func rollupRequests(rules: [String], capacity: Int? = nil, used: @escaping (Int) -> Void = { _ in }) async throws -> (day: [NoteRequest], period: [NoteRequest]) {
        let s = try await rollupStore(days: 16)
        let w = Writer(route: "local"); w.capacity = capacity
        let j = rollup(s, w, c: 40, rules: rules, used: used)
        _ = await j.run(stop: IdleStop())
        let levels = j.jobs.compactMap { $0["level"] as? Int }
        XCTAssertEqual(levels.count, w.requests.count)
        return (zip(levels, w.requests).filter { $0.0 == 2 }.map(\.1), zip(levels, w.requests).filter { $0.0 == 3 }.map(\.1))
    }

    func testWithNoMemoryRuleADayAndAPeriodRequestIsThePinnedPromptByteForByte() async throws {
        let r = try await rollupRequests(rules: [])
        XCTAssertFalse(r.day.isEmpty); XCTAssertFalse(r.period.isEmpty)
        let pinned = try resource("compaction-prompt.txt")
        for q in r.day + r.period { XCTAssertEqual(q.system, pinned) }
    }

    func testWithAMemoryRuleADayAndAPeriodRequestCarryItAfterThePinnedPrompt() async throws {
        let block = RulesBlock.renderMemory(["Keep every price."])
        let r = try await rollupRequests(rules: ["Keep every price."])
        XCTAssertFalse(r.day.isEmpty); XCTAssertFalse(r.period.isEmpty)
        let want = try resource("compaction-prompt.txt") + "\n\n" + block
        for q in r.day + r.period { XCTAssertEqual(q.system, want) }
    }

    func testTheSummaryRulesFitBesideASingleNoteWholeInListOrderAndTheRestAreReported() async throws {
        let list = ["Keep every price.", (0..<80).map { "longrule\($0)" }.joined(separator: " "), "Third."]
        // Capacity: the smallest unit is one note; the first rule fits beside it, the long one does not, and the third comes after it.
        let probe = try await rollupRequests(rules: [list[0]])
        let cap = tokens(probe.day[0].system) + tokens(probe.day[0].user) + probe.day[0].maxTokens + 20
        var reported: [Int] = []
        let r = try await rollupRequests(rules: list, capacity: cap, used: { reported.append($0) })
        XCTAssertFalse(r.day.isEmpty)
        for q in r.day + r.period {
            XCTAssertTrue(q.system.hasSuffix(RulesBlock.renderMemory([list[0]])))
            XCTAssertFalse(q.system.contains("longrule0"))
        }
        XCTAssertTrue(reported.allSatisfy { $0 == 1 })
    }
}
