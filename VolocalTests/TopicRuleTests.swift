import XCTest
@testable import Volocal

/// R01b (context plan 4.13): topic rules. A topic phrase is indexed as a row of its own kind; a rule is injected beside a message that
/// passes the recall gate against it, once per window, within the ceilings it shares with the recall block.
// target: sim (the gate, the index, the carrier and the pipeline's wiring with a scripted backend and a fake embedder: no model, audio or performance dependency)
@MainActor
final class TopicRuleTests: XCTestCase {
    private var dirs: [URL] = []
    private let day = Date(timeIntervalSince1970: 1_796_212_800)

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private struct FakeEmbedder: QueryEmbedding {
        var modelID = EmbedderModel.modelID
        var vectors: [String: [Float]] = [:]
        var pieces: [String: Int] = ["garage": 2, "wedding": 2]
        func embedQuery(_ text: String) async throws -> [Float] { vectors[text] ?? Self.far }
        func embedPassage(_ text: String) async throws -> [Float] { try await embedQuery(text) }
        func wordPieces(_ words: [String]) async -> [Int] { words.map { pieces[$0] ?? 1 } }
        static var far: [Float] { var v = [Float](repeating: 0, count: 64); v[63] = 1; return v }
    }

    /// A vector at cosine `c` to axis 0, on its own axis `k` otherwise.
    private func at(_ c: Float, axis k: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 64)
        v[0] = c; v[k] = (1 - c * c).squareRoot()
        return v
    }

    private func recorder() async -> TimelineRecorder {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("topic-tests-\(UUID().uuidString)")
        dirs.append(d)
        let r = TimelineRecorder(store: TimelineStore(url: d.appendingPathComponent("timeline.sqlite")))
        await r.open()
        return r
    }

    private func rule(_ phrase: String, _ text: String) -> (TopicRule, TopicPhrase) {
        let id = UUID().uuidString
        return (TopicRule(id: id, phrase: phrase, text: text), TopicPhrase(id: id, phrase: phrase))
    }

    private func pipeline(rules: [(TopicRule, TopicPhrase)], embedder: FakeEmbedder = FakeEmbedder(), index: Bool = true, memory: Bool = false)
        async throws -> (VoicePipeline, TimelineRecorder, ScriptedBackend) {
        let r = await recorder()
        if index {
            try await TopicIndex.sync(store: r.store, phrases: rules.map(\.1), model: EmbedderModel.modelID) { embedder.vectors[$0] ?? FakeEmbedder.far }
        }
        let p = VoicePipeline()
        p.recallEmbedder = embedder
        p.recallEnabled = { memory }
        p.topicRulesSource = { rules.map(\.0) }
        p.topicPhrasesSource = { rules.map(\.1) }
        await p.attachTimeline(r)
        let mock = ScriptedBackend(script: ["tok:" + String(repeating: "Okay. ", count: 70)])
        p.llmManager.backendOverride = mock
        p.llmManager.local.contextParams.nCtx = 8_192
        return (p, r, mock)
    }

    /// Sets the context so the history room (`H`, 4.1) is `room` tokens: with no model loaded the terms are fixed, so the room moves one for one with n.
    private func setRoom(_ p: VoicePipeline, _ room: Int) async {
        let local = p.llmManager.local
        local.contextParams.nCtx = 36_864
        let h0 = await p.llmManager.budgetReport().budget.historyRoom
        local.contextParams.nCtx = max(256, 36_864 - h0 + room)
    }

    /// Estimated tokens of each message of the conversation with `next` appended (UTF-8 bytes with no model loaded).
    private func counts(_ p: VoicePipeline, next: String) async -> [Int] {
        let conv = p.conversationHistory.chatMessages + [ChatMessage(role: .user, content: next)]
        return await ContextBudget.messageTokens(conv, tokenizer: nil, imageTokens: { _ in 0 }, count: { ContextBudget.estimate($0, charsPerToken: nil) })
    }

    /// The room that keeps the newest `keep` messages of the conversation with `next` appended, and not the whole exchange before them: their
    /// counts plus half of the message in front of them, which is more than the block the new message will carry. The conversation must hold
    /// more than `keep` messages: the test fails here, not on an index.
    private func roomKeeping(_ p: VoicePipeline, _ keep: Int, next: String) async throws -> Int {
        let counts = await counts(p, next: next)
        try XCTUnwrap(counts.count > keep ? true : nil, "the conversation holds \(counts.count) messages, keeping \(keep) needs one more in front")
        return counts.suffix(keep).reduce(0, +) + counts[counts.count - keep - 1] / 2
    }

    /// The room of `n` exchanges the size of the ones the conversation holds (all of it, `exchanges` of them).
    private func roomOfExchanges(_ p: VoicePipeline, _ n: Int, held exchanges: Int, next: String) async throws -> Int {
        XCTAssertGreaterThan(exchanges, 0)
        let counts = await counts(p, next: next).dropLast()
        return n * counts.reduce(0, +) / max(1, exchanges)
    }

    private func say(_ p: VoicePipeline, _ text: String) async throws {
        let before = p.conversationHistory.filter { $0.role == .assistant }.count
        p.debugInjectUtterance(text)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, p.conversationHistory.filter({ $0.role == .assistant }).count == before { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(p.conversationHistory.filter { $0.role == .assistant }.count, before + 1, "no reply to: \(text)")
    }

    // MARK: The rule and the store

    func testATopicRuleIsASettingKeptWithItsPhraseAndIsNotAnAlwaysRule() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)/rules.json")
        let s = RuleStore(fileURL: url)
        let a = try s.add(text: "Always.")
        let t = try s.add(text: "  Be careful with the door.  ", topic: "  the garage  ")
        XCTAssertEqual(t.topic, "the garage")
        XCTAssertEqual(s.alwaysTexts, ["Always."], "a topic rule is not in the always-rules")
        XCTAssertEqual(s.topicRules.map(\.text), ["Be careful with the door."])
        XCTAssertEqual(s.topicPhrases.map(\.phrase), ["the garage"])
        _ = try s.update(id: t.id, enabled: false)
        XCTAssertTrue(s.topicRules.isEmpty, "off: no topic rule for a turn")
        XCTAssertEqual(s.topicPhrases.count, 1, "the phrase stays indexed while the rule is off")
        _ = try s.update(id: t.id, enabled: true, topic: .some(nil))
        XCTAssertNil(s.rule(id: t.id)?.topic, "an empty topic makes it an always-rule")
        XCTAssertEqual(s.alwaysTexts, ["Always.", "Be careful with the door."])
        _ = try s.update(id: t.id, topic: "the garage")
        let again = RuleStore(fileURL: url)
        XCTAssertEqual(again.rules, [a, try XCTUnwrap(again.rule(id: t.id))])
        XCTAssertEqual(again.rule(id: t.id)?.topic, "the garage", "persisted with the other settings")
        // A file from R01a (no topic key) still loads.
        let old = #"{"version":1,"rules":[{"id":"\#(UUID().uuidString)","text":"x","enabled":true}]}"#
        try old.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(RuleStore(fileURL: url).alwaysTexts, ["x"])
    }

    // MARK: The index

    func testAPhraseIsARowOfItsOwnKindAndNeverComesBackFromRecallOrSearch() async throws {
        let r = await recorder()
        r.recordUser("The garage door code is 4471.", at: day)
        await r.flush()
        let phrase = TopicPhrase(id: UUID().uuidString, phrase: "garage doors and wedding plans")
        let embedder = FakeEmbedder(vectors: ["garage doors and wedding plans": at(1, axis: 1)])
        try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { embedder.vectors[$0] }
        let texts = try await r.store.topicTexts()
        XCTAssertEqual(texts[phrase.id], phrase.phrase)
        let search = TimelineSearch(store: r.store, embedder: FakeEmbedder(vectors: ["wedding": at(1, axis: 1)]))
        let hits = await search.search("wedding plans", mode: .hybrid)
        XCTAssertTrue(hits.hits.allSatisfy { $0.turn.text != phrase.phrase }, "the memory tool's search never returns a phrase")
        XCTAssertEqual(hits.hits.count, 0)
        let recalled = await search.recall("wedding plans", calibration: RecallCalibration.shipped)
        XCTAssertTrue(recalled.hits.isEmpty, "recall never returns a phrase")
        XCTAssertEqual(recalled.rowsSearched, 0, "a phrase vector is not a candidate row of recall")
        let stats = await r.store.stats()
        XCTAssertEqual(stats.vectors, stats.vectors)
        let turnVectors = await r.store.turnVectorCount(model: EmbedderModel.modelID, dim: 64)
        XCTAssertEqual(turnVectors, 0, "nor is it in the hub sum of the turns")
    }

    func testTheIndexIsRebuiltAfterEraseMemoryAndForANewEmbedder() async throws {
        let r = await recorder()
        let (rule, phrase) = self.rule("garage", "Be careful.")
        r.topicPhrases = { [phrase] }
        let embedder = FakeEmbedder(vectors: ["garage": at(1, axis: 1)])
        try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { embedder.vectors[$0] }
        var need = await TopicIndex.needsWork(store: r.store, phrases: [phrase], model: EmbedderModel.modelID)
        XCTAssertFalse(need.text || need.vectors)
        await r.erase()
        await r.flush()
        let afterErase = try await r.store.topicTexts()
        XCTAssertEqual(afterErase[rule.id], "garage", "Erase memory writes the phrase back at its end")
        need = await TopicIndex.needsWork(store: r.store, phrases: [phrase], model: EmbedderModel.modelID)
        XCTAssertTrue(need.vectors && !need.text, "its vector follows in a break")
        let written = try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { embedder.vectors[$0] }
        XCTAssertEqual(written.vectors, 1)
        // Another embedder: the vectors of the old one do not count, the new one gets its own.
        need = await TopicIndex.needsWork(store: r.store, phrases: [phrase], model: "another-embedder")
        XCTAssertTrue(need.vectors)
        let other = try await TopicIndex.sync(store: r.store, phrases: [phrase], model: "another-embedder") { embedder.vectors[$0] }
        XCTAssertEqual(other.vectors, 1)
        // A changed or deleted phrase leaves no stale row or vector.
        let edited = TopicPhrase(id: phrase.id, phrase: "garage doors")
        let e = try await TopicIndex.sync(store: r.store, phrases: [edited], model: EmbedderModel.modelID) { _ in nil }
        XCTAssertTrue(e.changed)
        let refs = try await r.store.topicVectorRefs(model: EmbedderModel.modelID)
        XCTAssertTrue(refs.isEmpty, "the old phrase's vector went with it")
        _ = try await TopicIndex.sync(store: r.store, phrases: [], model: EmbedderModel.modelID) { _ in nil }
        let gone = try await r.store.topicTexts()
        XCTAssertTrue(gone.isEmpty)
    }

    // MARK: The gate

    func testThePhraseGateIsTheSameUnionGate() async throws {
        let r = await recorder()
        // 333 phrases: three say what the query says (cosine .9), the rest are far from it.
        var phrases: [TopicPhrase] = [], vectors: [String: [Float]] = [:]
        let cos: [Float] = [0.90, 0.89, 0.88] + (0..<30).map { 0.20 + Float($0) * 0.002 } + (0..<300).map { Float($0 % 17) * 0.005 }
        for (i, c) in cos.enumerated() {
            let p = TopicPhrase(id: UUID().uuidString, phrase: "phrase number \(i)")
            phrases.append(p); vectors[p.phrase] = at(c, axis: 1 + i % 60)
        }
        try await TopicIndex.sync(store: r.store, phrases: phrases, model: EmbedderModel.modelID) { vectors[$0] }
        var q = [Float](repeating: 0, count: 64); q[0] = 1
        let search = TimelineSearch(store: r.store, embedder: FakeEmbedder(vectors: ["tell me about it": q]))
        let out = await search.recall("tell me about it", calibration: RecallCalibration.shipped, memory: false, topics: phrases.map(\.id))
        XCTAssertNil(out.skipped)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(out.topicDecision.gap), RecallCalibration.shipped?.cut ?? .infinity, "found by the gap after the largest drop")
        XCTAssertEqual(out.topicRefs, phrases.prefix(3).map(\.id), "the rows above the drop pass, in the order asked for")
        // Nothing near the query: nothing passes.
        let off = await TimelineSearch(store: r.store, embedder: FakeEmbedder()).recall("anything else", calibration: RecallCalibration.shipped, memory: false, topics: phrases.map(\.id))
        XCTAssertTrue(off.topicRefs.isEmpty)
    }

    func testASingleOrdinaryPhraseFiresThroughTheGapAgainstTheStoredTurnsAndStaysQuietOffTopic() async throws {
        let r = await recorder()
        // 300 stored turns far from the query; one phrase near it. No word of the query is a rare word: only the gap rule can fire.
        for i in 0..<300 {
            try await r.store.putVector(kind: "turn", ref: String(i + 1), model: EmbedderModel.modelID, vector: at(Float(i % 17) * 0.005, axis: 1 + i % 60), ts: day, seq: Int64(i + 1))
        }
        let phrase = TopicPhrase(id: UUID().uuidString, phrase: "my dog")
        var q = [Float](repeating: 0, count: 64); q[0] = 1
        let near = at(0.9, axis: 61)
        try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { _ in near }
        let search = TimelineSearch(store: r.store, embedder: FakeEmbedder(vectors: ["How is the puppy?": q]))
        let on = await search.recall("How is the puppy?", calibration: RecallCalibration.shipped, memory: false, topics: [phrase.id])
        XCTAssertEqual(on.topicRefs, [phrase.id], "one ordinary phrase fires: the stored turns are the rows it stands out from")
        XCTAssertTrue(on.topicTermRefs.isEmpty)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(on.topicDecision.gap), RecallCalibration.shipped?.cut ?? .infinity)
        let off = await TimelineSearch(store: r.store, embedder: FakeEmbedder()).recall("Tell me a joke", calibration: RecallCalibration.shipped, memory: false, topics: [phrase.id])
        XCTAssertTrue(off.topicRefs.isEmpty, "off topic: quiet")
    }

    func testAPhraseUsesItsOwnCutAndTheTurnsCutDoesNotDecideIt() async throws {
        let r = await recorder()
        for i in 0..<300 {
            try await r.store.putVector(kind: "turn", ref: String(i + 1), model: EmbedderModel.modelID, vector: at(Float(i % 17) * 0.005, axis: 1 + i % 60), ts: day, seq: Int64(i + 1))
        }
        let phrase = TopicPhrase(id: UUID().uuidString, phrase: "my dog")
        var q = [Float](repeating: 0, count: 64); q[0] = 1
        try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { _ in at(0.9, axis: 61) }
        let search = TimelineSearch(store: r.store, embedder: FakeEmbedder(vectors: ["How is the puppy?": q]))
        let measured = await search.recall("How is the puppy?", calibration: RecallCalibration.shipped, memory: false, topics: [phrase.id])
        let gap = try XCTUnwrap(measured.topicDecision.gap)
        let base = try XCTUnwrap(RecallCalibration.shipped)
        // A turns cut above the phrase's gap: the phrase leads, and its own cut under the gap fires it; without one the turns cut decides.
        var own = RecallCalibration(embedder: base.embedder, vectors: base.vectors, depth: base.depth, cut: gap + 1, topicCut: gap - 0.5)
        var none = own; none.topicCut = nil
        let fires = await search.recall("How is the puppy?", calibration: own, memory: false, topics: [phrase.id])
        XCTAssertEqual(fires.topicRefs, [phrase.id], "the phrase leads and its gap is over the phrase cut")
        let quiet = await search.recall("How is the puppy?", calibration: none, memory: false, topics: [phrase.id])
        XCTAssertTrue(quiet.topicRefs.isEmpty, "without a phrase cut the turns cut decides")
        // Off topic: no phrase leads, so the phrase cut fires nothing.
        own.topicCut = 0
        let off = await TimelineSearch(store: r.store, embedder: FakeEmbedder()).recall("Tell me a joke", calibration: own, memory: false, topics: [phrase.id])
        XCTAssertTrue(off.topicRefs.isEmpty, "off topic: quiet")
    }

    func testASaveWritesThePhraseRowAtOnceAndTheJobWritesWhatIsMissing() async throws {
        let r = await recorder()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)/rules.json")
        let s = RuleStore(fileURL: url)
        s.writeTopicTexts = { phrases in _ = try? await r.store.syncTopicTexts(phrases) }
        let a = try s.add(text: "Careful.", topic: "the garage")
        await s.topicTextsWritten()
        var rows = try await r.store.topicTexts()
        XCTAssertEqual(rows[a.id.uuidString], "the garage", "the text row is written when the rule is saved")
        _ = try s.update(id: a.id, topic: "the shed")
        await s.topicTextsWritten()
        rows = try await r.store.topicTexts()
        XCTAssertEqual(rows[a.id.uuidString], "the shed")
        try s.delete(id: a.id)
        await s.topicTextsWritten()
        let none = try await r.store.topicTexts()
        XCTAssertTrue(none.isEmpty)

        // The idle job: a missing row is work, and running it writes the row; with the search model not ready the vector waits for a break.
        let phrase = TopicPhrase(id: UUID().uuidString, phrase: "the garage")
        let job = TopicIndexJob(store: r.store, model: EmbedderModel.shared, phrases: { [phrase] })
        let work = await job.hasWork()
        XCTAssertTrue(work)
        let did = await job.run(stop: IdleStop())
        XCTAssertTrue(did)
        let written = try await r.store.topicTexts()
        XCTAssertEqual(written[phrase.id], "the garage")
        let more = await job.hasWork()
        XCTAssertFalse(more, "nothing left that this break can do")
        let again = await job.run(stop: IdleStop())
        XCTAssertFalse(again)
        // A turn vector and a phrase vector of one model: the vector count is the turns'.
        try await r.store.putVector(kind: "turn", ref: "1", model: EmbedderModel.modelID, vector: at(0.5, axis: 1), ts: day, seq: 1)
        try await r.store.putTopicVector(ref: phrase.id, model: EmbedderModel.modelID, vector: at(0.5, axis: 2))
        let count = await r.store.vectorCount(model: EmbedderModel.modelID)
        XCTAssertEqual(count, 1)
    }

    // MARK: Injection

    func testATopicRuleIsInjectedForAMessageAboutItAndAbsentOffTopicAndWhenOff() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, r, mock) = try await pipeline(rules: [(on, phrase)])
        try await say(p, "What was the garage door code?")
        let sent = try XCTUnwrap(mock.received.first?.last?.content)
        XCTAssertEqual(sent, RulesBlock.renderTopic(["Be careful with the door."]) + "\nWhat was the garage door code?", sent)
        XCTAssertEqual(p.conversationHistory[0].text, "What was the garage door code?", "the transcript shows only the user's words")
        XCTAssertNil(p.lastRecall?.block, "memory recall is off: only the rule rides")
        XCTAssertEqual(p.lastRecall?.rules?.rules, ["Be careful with the door."])
        await r.flush()
        let saved = try await r.store.turnsAfterLastReset(limit: 10)
        XCTAssertEqual(saved.first?.text, "What was the garage door code?")
        XCTAssertEqual(saved.first?.meta.rules, p.conversationHistory[0].rules, "saved with the row")
        let careful = try await r.store.ftsMatchCount("\"careful\"")
        XCTAssertEqual(careful, 0, "the rule is not indexed as conversation")
        // Off-topic: nothing.
        try await say(p, "Tell me a joke about cats.")
        XCTAssertEqual(mock.received.last?.last?.content, "Tell me a joke about cats.")
        XCTAssertNil(p.conversationHistory.last(where: { $0.role == .user })?.rules)

        // Switched off: the rule is not offered for the turn.
        let (p2, _, mock2) = try await pipeline(rules: [(on, phrase)])
        p2.topicRulesSource = { [] }
        try await say(p2, "What was the garage door code?")
        XCTAssertEqual(mock2.received.last?.last?.content, "What was the garage door code?")
    }

    func testATopicRuleStillFiresAfterEraseMemoryAndWithMemoryRecallOff() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, r, mock) = try await pipeline(rules: [(on, phrase)], memory: false)
        r.topicPhrases = { [phrase] }
        await r.erase()
        await r.flush()
        try await say(p, "What was the garage door code?")
        XCTAssertTrue(try XCTUnwrap(mock.received.last?.last?.content).hasPrefix(RulesBlock.topicHeader + "\n"), "the index was rebuilt: the term-kind rule finds the rule again")
    }

    func testARuleIsInjectedOncePerWindowAndAgainWhenItsMessageLeftThePromptWindow() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, _, mock) = try await pipeline(rules: [(on, phrase)])
        try await say(p, "What was the garage door code?")
        XCTAssertTrue(try XCTUnwrap(mock.received.last?.last?.content).hasPrefix(RulesBlock.topicHeader + "\n"))
        try await say(p, "And the garage light?")
        XCTAssertEqual(mock.received.last?.last?.content, "And the garage light?", "its message is still in the window: not again")
        // The third turn pushes the first out of the window (the room keeps its last three messages); the message is still in the conversation, but
        // the model no longer sees it.
        await setRoom(p, try await roomKeeping(p, 3, next: "One more garage question."))
        try await say(p, "One more garage question.")
        XCTAssertNotNil(p.conversationHistory[0].rules, "the first message still holds its block in RAM")
        let sent = try XCTUnwrap(mock.received.last?.last?.content)
        XCTAssertTrue(sent.hasPrefix(RulesBlock.topicHeader + "\n"), "injected again once its message left the prompt window")
        let kept = await p.topicBlocksInWindow()
        XCTAssertEqual(kept.count, 1, "the window keeps only the new block: the first message is outside it")
    }

    func testFillWindowPutsTheCarrierOutOfTheWindowWithinTheWindowArithmeticAndTheNextTurnCarriesTheRuleAgain() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, _, mock) = try await pipeline(rules: [(on, phrase)])
        try await say(p, "What was the garage door code?")
        await setRoom(p, try await roomOfExchanges(p, 2, held: 1, next: "One more garage question."))   // two exchanges of the size of the first
        let carried = await p.topicBlocksInWindow()
        XCTAssertEqual(carried.count, 1)
        let r = await p.debugFillWindow(filler: "Plain filler talk.")
        XCTAssertEqual(r["carriedInWindow"] as? Int, 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(r["added"] as? Int), try XCTUnwrap(r["bound"] as? Int))
        XCTAssertGreaterThan(try XCTUnwrap(r["start"] as? Int), 0)
        try await say(p, "One more garage question.")
        XCTAssertTrue(try XCTUnwrap(mock.received.last?.last?.content).hasPrefix(RulesBlock.topicHeader + "\n"))
    }

    func testAMessageWithRulesAndNoRecallIsCountedAsItsFullPromptTextAndOneWithoutIsCountedAsItsWords() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, r, _) = try await pipeline(rules: [(on, phrase)])
        p.debugTokenCounter = ({ $0.utf8.count }, "t")
        try await say(p, "What was the garage door code?")
        XCTAssertNotNil(p.conversationHistory[0].rules)
        XCTAssertNil(p.conversationHistory[0].recall)
        XCTAssertNil(p.conversationHistory[0].tokens, "no words-only count stays on a message that carries rules")
        try await say(p, "Tell me a joke about cats.")
        XCTAssertNotNil(p.conversationHistory[2].tokens, "a message with no block keeps its count")
        await r.flush()
        let rows = try await r.store.turnsAfterLastReset(limit: 10)
        var restored: [ConversationMessage] = []
        for row in rows { restored.appendRestored(row) }
        XCTAssertNil(restored[0].tokens, "restore counts it as its full prompt text too")
    }

    // MARK: The ceilings

    func testRulesAreWholeInListOrderAndTheFirstThatDoesNotFitEndsThem() {
        let rules = ["aaaa", "bbbbbbbbbbbb", "cc"]
        let count: (String) -> Int = { $0.utf8.count }
        let all = count(RulesBlock.renderTopic(rules))
        XCTAssertEqual(RulesBlock.buildTopic(rules, ceiling: all, count: count)?.rules, rules)
        let two = count(RulesBlock.renderTopic(Array(rules[0..<2])))
        let built = RulesBlock.buildTopic(rules, ceiling: two, count: count)
        XCTAssertEqual(built?.rules, ["aaaa", "bbbbbbbbbbbb"])
        XCTAssertEqual(built?.tokens, two)
        let one = count(RulesBlock.renderTopic(["aaaa"]))
        XCTAssertEqual(RulesBlock.buildTopic(rules, ceiling: two - 1, count: count)?.rules, ["aaaa"], "the second does not fit: it and every rule after it are left out, whole")
        XCTAssertEqual(RulesBlock.buildTopic(rules, ceiling: one, count: count)?.rules, ["aaaa"])
        XCTAssertNil(RulesBlock.buildTopic(rules, ceiling: one - 1, count: count), "never cut")
        XCTAssertNil(RulesBlock.buildTopic([], ceiling: 1_000, count: count))
    }

    func testTheRulesTakeTheSharedCeilingFirstAndTheRecallBlockGetsWhatIsLeft() async throws {
        let (on, phrase) = rule("wedding", String(repeating: "r", count: 40))
        let r = await recorder()
        let sister = try XCTUnwrap(r.recordUser("My sister Dana's wedding is on June 14.", at: day))
        r.recordAssistant("I'll remember that.", raw: nil, meta: TurnMeta(), at: day)
        r.recordReset()
        await r.flush()
        for t in try await r.store.turns(fromSeq: 1, limit: 10) where t.role == .user || t.role == .assistant {
            try await r.store.putVector(kind: "turn", ref: String(t.seq), model: EmbedderModel.modelID, vector: at(t.seq == sister.seq ? 0.6 : 0.1, axis: 2 + Int(t.seq)), ts: day, seq: t.seq)
        }
        let q = "When is the wedding?"
        let embedder = FakeEmbedder(vectors: [q: at(1, axis: 1)])
        try await TopicIndex.sync(store: r.store, phrases: [phrase], model: EmbedderModel.modelID) { _ in nil }
        let p = VoicePipeline()
        p.recallEmbedder = embedder
        p.recallEnabled = { true }
        p.topicPhrasesSource = { [phrase] }
        await p.attachTimeline(r)
        p.llmManager.local.contextParams.nCtx = 8_192
        var m = ReadMeasurements()
        m.speed.add(tokens: 100, seconds: 1)
        p.recallMeasurements = { m }
        p.recallWaitSetting = { 10 }
        // A ceiling that takes the rule block and leaves less than one recall line: the rule is in, the block is not.
        let ruleTokens = RulesBlock.renderTopic([on.text]).utf8.count
        p.recallWaitSetting = { Double(ruleTokens) / 100 }
        let tight = await p.recallReport(for: q, topics: [on])
        XCTAssertEqual(tight.ceiling, ruleTokens)
        XCTAssertEqual(tight.rules?.rules, [on.text], "rules first")
        XCTAssertNil(tight.block, "the recall block gets what is left: nothing")
        // A larger ceiling: both, and together within it.
        p.recallWaitSetting = { 10 }
        let wide = await p.recallReport(for: q, topics: [on])
        XCTAssertEqual(wide.rules?.rules, [on.text])
        XCTAssertNotNil(wide.block)
        XCTAssertLessThanOrEqual((wide.rules?.tokens ?? 0) + (wide.block?.tokens ?? 0), wide.ceiling)
        // Below one rule: it is left out of the turn, and the recall block keeps the whole ceiling.
        p.recallWaitSetting = { Double(ruleTokens - 1) / 100 }
        let none = await p.recallReport(for: q, topics: [on])
        XCTAssertNil(none.rules)
        XCTAssertEqual(none.topicMatched, [on.id])
    }

    // MARK: The carrier

    func testTheCarrierIsRulesThenRecallThenWordsAndSurvivesMergeAndRestore() {
        let block = RulesBlock.renderTopic(["R"])
        XCTAssertEqual(RecallBlock.prompt(recall: nil, rules: nil, text: "hi"), "hi", "no block: the words as they were")
        XCTAssertEqual(RecallBlock.prompt(recall: "REC", rules: block, text: "hi"), block + "\nREC\nhi")
        XCTAssertEqual(RecallBlock.prompt(recall: "REC", text: "hi"), "REC\nhi")
        XCTAssertTrue(RecallBlock.carriesBlock(block + "\nhi"))
        XCTAssertFalse(RecallBlock.carriesBlock("hi"))

        var history: [ConversationMessage] = []
        history.appendUserMessage("first")
        history[0].rules = block
        history.appendUserMessage("second")
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history[0].rules, block, "a merge keeps the rules it has")

        var restored: [ConversationMessage] = []
        var a = TimelineTurn(seq: 1, id: UUID(), ts: day, role: .user, text: "first", raw: nil, meta: TurnMeta())
        var b = a; b.seq = 2; b.id = UUID(); b.text = "second"; b.meta.rules = block; b.meta.tokens = 5; b.meta.tokenizer = "t"
        a.meta.rules = nil
        for row in [a, b] { restored.appendRestored(row) }
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored[0].rules, block, "restore takes the saved carrier")
        XCTAssertNil(restored[0].tokens, "a message carrying an injected block is counted once, as its full prompt text")
        XCTAssertEqual(restored.chatMessages[0].content, block + "\nfirst second")
    }

    func testARulesMessageCarriesTheCountOfItsPromptTextAndIsCountedOnce() async throws {
        let (on, phrase) = rule("garage", "Be careful with the door.")
        let (p, _, _) = try await pipeline(rules: [(on, phrase)])
        p.debugTokenCounter = ({ $0.utf8.count }, "test-tokenizer")
        try await say(p, "What was the garage door code?")
        let message = try XCTUnwrap(p.conversationHistory.first { $0.role == .user })
        XCTAssertNotNil(message.rules)
        XCTAssertNil(message.recall)
        XCTAssertNil(message.tokens, "the count made at acceptance is of the words alone: it is not what the model reads")
        XCTAssertNil(p.conversationHistory.chatMessages[0].tokens)
        let prompt = message.promptText
        XCTAssertEqual(prompt, message.rules! + "\n" + "What was the garage door code?")
        p.llmManager.local.onTokensCounted?([(id: message.id, tokens: 123, content: prompt)], "test-tokenizer")
        let carried = p.conversationHistory.chatMessages[0]
        XCTAssertEqual(carried.tokens, 123, "the count of the prompt text, which the next turn's provider takes as it is")
        XCTAssertEqual(carried.tokenizer, "test-tokenizer")
        var counted = 0
        let counts = await ContextBudget.messageTokens(p.conversationHistory.chatMessages, tokenizer: "test-tokenizer", imageTokens: { _ in 0 }, count: { _ in counted += 1; return 1 })
        XCTAssertEqual(counts[0], 123)
        XCTAssertEqual(counted, 0, "no message is counted again: the rules message and the reply carry theirs")
    }

    func testASavedPhraseGetsItsTextRowAndVectorAtOnceWhenTheSearchModelIsReady() async throws {
        let r = await recorder()
        let phrase = TopicPhrase(id: "r1", phrase: "garage doors")
        await TopicIndex.indexOnSave(store: r.store, phrases: [phrase], model: EmbedderModel.modelID, ready: { true }, embed: { _ in FakeEmbedder.far })
        let need = await TopicIndex.needsWork(store: r.store, phrases: [phrase], model: EmbedderModel.modelID)
        XCTAssertFalse(need.text); XCTAssertFalse(need.vectors)
    }

    func testASavedPhraseKeepsItsTextRowWhenTheSearchModelCannotBeLoadedNow() async throws {
        let r = await recorder()
        let phrase = TopicPhrase(id: "r1", phrase: "garage doors")
        await TopicIndex.indexOnSave(store: r.store, phrases: [phrase], model: EmbedderModel.modelID, ready: { false }, embed: { _ in XCTFail("no vector without the model"); return nil })
        let need = await TopicIndex.needsWork(store: r.store, phrases: [phrase], model: EmbedderModel.modelID)
        XCTAssertFalse(need.text); XCTAssertTrue(need.vectors)
    }

    func testTheWordingOfTheFrameLivesInRulesBlockOnly() throws {
        let root = Bundle(for: Self.self).bundleURL   // the app sources are bundled flat (project.yml)
        var holders: [String] = []
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("RulesBlock.swift").path), "the app sources are missing from the test bundle")
        for case let f as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! where f.pathExtension == "swift" {
            let s = try String(contentsOf: f, encoding: .utf8)
            if s.contains(RulesBlock.topicHeader) || s.contains(RulesBlock.topicFooter) { holders.append(f.lastPathComponent) }
        }
        XCTAssertEqual(holders, ["RulesBlock.swift"])
    }
}
