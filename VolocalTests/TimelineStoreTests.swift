import XCTest
@testable import Volocal

// target: sim (SQLite store, recorder and restore logic: no model, audio, thermal, lock or performance dependency)
@MainActor
final class TimelineStoreTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func url() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-tests-\(UUID().uuidString)")
        dirs.append(d)
        return d.appendingPathComponent("timeline").appendingPathComponent("timeline.sqlite")
    }

    private func recorder(_ url: URL) async -> TimelineRecorder {
        let r = TimelineRecorder(store: TimelineStore(url: url))
        await r.open()
        return r
    }

    func testSchemaIsCreatedWithFTS5() async throws {
        let store = TimelineStore(url: url())
        try await store.open()
        let version = await store.userVersion()
        XCTAssertEqual(version, TimelineSchema.migrations.count)
        for t in TimelineSchema.tables {
            let n = await store.count(t)
            XCTAssertEqual(n, 0, t)
        }
        let fts = await store.hasFTS5()
        XCTAssertTrue(fts)
    }

    func testMigrationAddsOnlyTheNewVersionAndKeepsRows() async throws {
        let u = url()
        let v1 = TimelineStore(url: u)
        try await v1.open()
        try await v1.append(TimelineTurn(seq: 1, id: UUID(), ts: Date(), role: .user, text: "kept across the migration"))
        await v1.close()
        let v2 = TimelineStore(url: u, migrations: TimelineSchema.migrations + [["CREATE TABLE extra(x INTEGER)"]])
        try await v2.open()
        let version = await v2.userVersion()
        XCTAssertEqual(version, TimelineSchema.migrations.count + 1)
        let extra = await v2.count("extra"), turns = await v2.count("turns")
        XCTAssertEqual(extra, 0)
        XCTAssertEqual(turns, 1)
    }

    func testTurnRoundTripsAndSurvivesReopen() async throws {
        let u = url()
        let id = UUID(), ts = Date(timeIntervalSince1970: 1_800_000_000.25)
        let turn = TimelineTurn(seq: 1, id: id, ts: ts, role: .assistant, text: "The café is on Élan street.", raw: "[mood:happy:3]The café is on Élan street.",
                                meta: TurnMeta(mood: "happy:3", model: "qwen", route: "local", interrupted: nil, image: nil))
        let a = TimelineStore(url: u)
        try await a.open()
        try await a.append(turn)
        await a.close()
        let b = TimelineStore(url: u)
        try await b.open()
        let rows = try await b.turns()
        XCTAssertEqual(rows, [turn])
        let hits = try await b.ftsMatchCount("cafe OR streets")
        XCTAssertEqual(hits, 1, "the text is indexed, stemmed and accent-folded")
        let last = try await b.lastSeq()
        XCTAssertEqual(last, 1)
    }

    func testRestoreReturnsTheTurnsAfterTheLastResetInOrder() async throws {
        let r = await recorder(url())
        r.recordUser("before the reset")
        r.recordAssistant("old reply", raw: nil, meta: TurnMeta())
        r.recordReset()
        r.recordReset()   // a second reset of an empty window adds no marker
        let u1 = try XCTUnwrap(r.recordUser("my dog is called Biscuit"))
        let a1 = try XCTUnwrap(r.recordAssistant("Nice name.", raw: "[mood:happy:2]Nice name.", meta: TurnMeta(mood: "happy:2")))
        r.recordUser("what")
        let window = await r.restoreWindow(tokens: 36_864)
        XCTAssertEqual(window.map(\.text), ["my dog is called Biscuit", "Nice name.", "what"])
        XCTAssertEqual(window.map(\.seq), [u1.seq, a1.seq, a1.seq + 1])
        XCTAssertEqual(window[0].id, u1.id)
        XCTAssertEqual(window[1].rawText, "[mood:happy:2]Nice name.")
        XCTAssertEqual(window[1].timestamp.timeIntervalSince1970, a1.ts.timeIntervalSince1970, accuracy: 0.001)
        let all = try await r.store.turns()
        XCTAssertEqual(all.map(\.role), [.user, .assistant, .reset, .user, .assistant, .user])
    }

    func testMergedUtterancesAreSeparateRowsAndTheMessageKeepsTheFirst() async throws {
        let u = url()
        let r = await recorder(u)
        var live: [ConversationMessage] = []
        let first = try XCTUnwrap(r.recordUser("turn on"))
        live.appendUserMessage("turn on", row: first)
        // The reply to it is cut by a barge-in: saved as interrupted, not part of the window.
        r.recordAssistant("Sure, I", raw: nil, meta: TurnMeta(interrupted: true))
        let second = try XCTUnwrap(r.recordUser("the lights"))
        live.appendUserMessage("the lights", row: second)
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live[0].text, "turn on the lights")
        XCTAssertEqual(live[0].id, first.id)
        XCTAssertEqual(live[0].seq, first.seq)
        XCTAssertEqual(live[0].timestamp, first.ts)

        await r.flush()
        let rows = try await r.store.turns()
        XCTAssertEqual(rows.map(\.text), ["turn on", "Sure, I", "the lights"])
        XCTAssertEqual(rows[1].meta.interrupted, true)

        // A relaunch rebuilds the same window from the rows.
        let again = await recorder(u)
        let restored = await again.restoreWindow(tokens: 36_864)
        XCTAssertEqual(restored.map(\.text), ["turn on the lights"])
        XCTAssertEqual(restored[0].id, first.id)
        XCTAssertEqual(restored[0].seq, first.seq)
        XCTAssertEqual(again.nextSeq, second.seq + 1)
    }

    func testRestoreKeepsTheNewestWholeExchangesThatFitTheTokens() async throws {
        let r = await recorder(url())
        for i in 0..<6 {
            let u = try XCTUnwrap(r.recordUser("q\(i)"))
            let a = try XCTUnwrap(r.recordAssistant("a\(i)", raw: nil, meta: TurnMeta()))
            r.recordTokens(seq: u.seq, tokens: 10, tokenizer: "m.gguf")
            r.recordTokens(seq: a.seq, tokens: 10, tokenizer: "m.gguf")
        }
        let window = await r.restoreWindow(tokens: 45)
        XCTAssertEqual(window.map(\.text), ["q4", "a4", "q5", "a5"], "two exchanges of 20 fit 45; a third would be 60")
        let all = await r.restoreWindow(tokens: 120)
        XCTAssertEqual(all.count, 12, "every exchange fits: nothing but the tokens limits the restore")
    }

    func testRestoreOfSeveralHundredMessagesIsComplete() async throws {
        let r = await recorder(url())
        for i in 0..<400 {
            let u = try XCTUnwrap(r.recordUser("q\(i)"))
            let a = try XCTUnwrap(r.recordAssistant("a\(i)", raw: nil, meta: TurnMeta()))
            r.recordTokens(seq: u.seq, tokens: 5, tokenizer: "m.gguf")
            r.recordTokens(seq: a.seq, tokens: 5, tokenizer: "m.gguf")
        }
        let window = await r.restoreWindow(tokens: 36_864)
        XCTAssertEqual(window.count, 800, "no entry cap")
        XCTAssertEqual(window.first?.text, "q0")
    }

    func testRowsWithoutCountsAreCountedByTheRatioOfTheRowsThatHaveOne() async throws {
        let r = await recorder(url())
        // Ten characters per token in the rows that have a count.
        for i in 0..<3 {
            let u = try XCTUnwrap(r.recordUser(String(repeating: "x", count: 100)))
            r.recordTokens(seq: u.seq, tokens: 10, tokenizer: "m.gguf")
            r.recordAssistant("a\(i)", raw: nil, meta: TurnMeta())
        }
        // Rows saved before counts existed: 200 characters each, about 20 tokens at that ratio.
        r.recordUser(String(repeating: "y", count: 200))
        r.recordAssistant(String(repeating: "z", count: 200), raw: nil, meta: TurnMeta())
        let window = await r.restoreWindow(tokens: 45)
        XCTAssertEqual(window.map { String($0.text.prefix(1)) }, ["y", "z"], "the newest exchange (about 40 tokens) fits, the one before does not")
    }

    func testRowsWithoutAnyCountAreCountedByBytesAndNeverTakeMoreThanFits() async throws {
        let r = await recorder(url())
        for _ in 0..<4 {
            r.recordUser(String(repeating: "q", count: 10))
            r.recordAssistant(String(repeating: "a", count: 10), raw: nil, meta: TurnMeta())
        }
        let window = await r.restoreWindow(tokens: 45)
        XCTAssertEqual(window.count, 4, "20 bytes an exchange: two exchanges fit 45 tokens")
    }

    func testAPictureTurnIsRestoredAsTextOnly() async throws {
        let r = await recorder(url())
        r.recordUser("what is this", image: true)
        let window = await r.restoreWindow(tokens: 36_864)
        XCTAssertEqual(window.map(\.text), ["(camera image) what is this"])
        XCTAssertTrue(window[0].images.isEmpty)
        let rows = try await r.store.turns()
        XCTAssertEqual(rows[0].text, "what is this")
        XCTAssertEqual(rows[0].meta.image, true)
    }

    func testEraseEmptiesEveryTableAndTheLiveWindow() async throws {
        let r = await recorder(url())
        var cleared = 0
        r.onErase = { cleared += 1 }
        let row = try XCTUnwrap(r.recordUser("remember the number 4417"))
        r.recordAssistant("Got it.", raw: nil, meta: TurnMeta())
        await r.flush()
        try await r.store.putVector(kind: "turn", ref: String(row.seq), model: "m", vector: [0.5, -0.5, 0.25], ts: row.ts, seq: row.seq)
        await r.refreshStats()
        XCTAssertEqual(r.stats.turns, 2)
        XCTAssertEqual(r.stats.vectors, 1)
        XCTAssertNotNil(r.stats.firstTurn)

        await r.erase()
        XCTAssertEqual(cleared, 1)
        for t in TimelineSchema.tables {
            let n = await r.store.count(t)
            XCTAssertEqual(n, 0, t)
        }
        XCTAssertEqual(r.stats.turns, 0)
        XCTAssertEqual(MemoryCopy.statsLine(r.stats), "Nothing saved yet")
        // A new timeline starts; its numbering never reuses a number that a queued or failed write could hold.
        let before = r.nextSeq
        let next = try XCTUnwrap(r.recordUser("hello again"))
        XCTAssertEqual(next.seq, before)
        let window = await r.restoreWindow(tokens: 36_864)
        XCTAssertEqual(window.map(\.text), ["hello again"])
        XCTAssertEqual(r.writeErrors, 0)
    }

    func testARemoteReplyKeepsItsRouteAndModel() async throws {
        let u = url()
        let r = await recorder(u)
        r.recordUser("hi")
        let saved = try XCTUnwrap(r.recordAssistant("hello", raw: "[mood:happy] hello", meta: TurnMeta(mood: "happy:2", model: "gpt-remote", route: "remote")))
        await r.flush()
        let last = try await r.store.lastTurns(limit: 1)
        let row = try XCTUnwrap(last.last)
        XCTAssertEqual(row.id, saved.id)
        XCTAssertEqual(row.meta.route, "remote")
        XCTAssertEqual(row.meta.model, "gpt-remote")
        XCTAssertEqual(row.raw, "[mood:happy] hello")
    }

    // MARK: The pipeline's wiring

    /// Seeded turns are rows, Reset chat writes one marker, a reply cut while it streams is saved as interrupted,
    /// and a second launch gets the window back without it.
    func testPipelineSavesRestoresAndFlagsACutReply() async throws {
        let u = url()
        let r = await recorder(u)
        let pipeline = VoicePipeline()
        pipeline.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await pipeline.attachTimeline(r)
        await pipeline.attachTimeline(r)   // the second caller (app start has two) changes nothing
        pipeline.debugSeedHistory([(.user, "old question"), (.assistant, "old answer")])
        pipeline.resetChat()
        pipeline.resetChat()
        pipeline.debugSeedHistory([(.user, "my cat is Mango"), (.assistant, "noted")])
        XCTAssertEqual(pipeline.conversationHistory.compactMap(\.seq).count, 2)

        // A reply that is streaming when the next one starts is cut: its text so far becomes an interrupted row.
        pipeline.debugInjectAssistant(String(repeating: "word ", count: 200), chunk: 5, delayMs: 20)
        for _ in 0..<300 where pipeline.currentResponse.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(pipeline.currentResponse.isEmpty)
        pipeline.resetChat()
        await r.flush()

        let rows = try await r.store.turns(fromSeq: 0, limit: 100)
        XCTAssertEqual(rows.map(\.role), [.user, .assistant, .reset, .user, .assistant, .assistant, .reset])
        XCTAssertEqual(rows[5].meta.interrupted, true)
        XCTAssertTrue(rows[5].text.hasPrefix("word"))
        XCTAssertTrue(pipeline.conversationHistory.isEmpty)

        // Everything is before the last reset: the window of a new launch is empty.
        await r.store.close()
        let second = VoicePipeline()
        second.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await second.attachTimeline(await recorder(u))
        XCTAssertTrue(second.conversationHistory.isEmpty)
    }

    func testANewLaunchGetsTheConversationBack() async throws {
        let u = url()
        let r = await recorder(u)
        let pipeline = VoicePipeline()
        pipeline.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await pipeline.attachTimeline(r)
        pipeline.debugSeedHistory([(.user, "my cat is Mango"), (.assistant, "noted")])
        let live = pipeline.conversationHistory
        await r.flush()
        await r.store.close()

        let second = VoicePipeline()

        second.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        await second.attachTimeline(await recorder(u))
        XCTAssertEqual(second.conversationHistory.map(\.id), live.map(\.id))
        XCTAssertEqual(second.conversationHistory.map(\.seq), live.map(\.seq))
        XCTAssertEqual(second.conversationHistory.map(\.text), ["my cat is Mango", "noted"])
    }

    func testAFailedWriteIsCountedAndNeverThrows() async throws {
        let r = await recorder(url())
        r.recordUser("one")
        await r.flush()
        await r.store.close()
        XCTAssertNotNil(r.recordUser("two"), "the turn still gets its row identity")
        await r.flush()
        for _ in 0..<200 where r.writeErrors == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(r.writeErrors, 1)
    }

    func testFileIsProtectedUntilFirstUnlockAndInTheBackup() async throws {
        let u = url()
        let store = TimelineStore(url: u)
        try await store.open()
        try await store.append(TimelineTurn(seq: 1, id: UUID(), ts: Date(), role: .user, text: "x"))
        let excluded = try u.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertNotEqual(excluded, true)
        let dirExcluded = try u.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertNotEqual(dirExcluded, true)
        #if !targetEnvironment(simulator)
        // The Simulator's file system has no data protection classes.
        let protection = try FileManager.default.attributesOfItem(atPath: u.path)[.protectionKey] as? FileProtectionType
        XCTAssertEqual(protection, .completeUntilFirstUserAuthentication)
        #endif
    }
}
