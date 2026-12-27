import XCTest
@testable import Volocal

// target: sim (the note job over a fake writer and a temporary store: no model, audio, thermal, lock or performance dependency)
/// The note job of context plan 4.3, 4.5: written in the breaks, in order, saved with their facts, the remedies after a rejection, `c`, and the
/// remote writer with the local fallback.
@MainActor
final class NoteJobTests: XCTestCase {
    private var dirs: [URL] = []
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func tokens(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }

    /// A writer that answers from `answer`, which sees the request.
    private final class Writer: NoteWriter {
        let route: String
        var modelID: String?
        var calibratedChunk: Int?
        var requests: [NoteRequest] = []
        var answer: (NoteRequest) -> NoteWriteResult
        init(route: String = "local", model: String? = "model.gguf", answer: @escaping (NoteRequest) -> NoteWriteResult) { self.route = route; modelID = model; self.answer = answer }
        func write(_ r: NoteRequest, stop: IdleStop) async -> NoteWriteResult { requests.append(r); return answer(r) }
        static func note(_ text: String = "A short note.", facts: [String] = []) -> NoteWriteResult {
            .written(NoteOutput(text: "NOTE: \(text)\nFACTS:\n" + (facts.isEmpty ? "- none" : facts.map { "- \($0)" }.joined(separator: "\n")), finished: true, tokens: nil))
        }
    }

    private func store(rows: Int, exchangeWords: Int = 6) async throws -> TimelineStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("notejob-\(UUID().uuidString)")
        dirs.append(d)
        let s = TimelineStore(url: d.appendingPathComponent("timeline.sqlite"))
        try await s.open()
        for i in 0..<rows {
            let seq = Int64(i * 2 + 1)
            let body = (0..<exchangeWords).map { "word\(i)x\($0)" }.joined(separator: " ")
            try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq)), role: .user, text: "question \(body)"))
            try await s.append(TimelineTurn(seq: seq + 1, id: UUID(), ts: t0.addingTimeInterval(Double(seq + 1)), role: .assistant, text: "answer \(body)"))
        }
        return s
    }

    private func job(_ s: TimelineStore, _ writers: [NoteWriter], final: Bool = true, pending: Bool = false, written: @escaping () -> Void = {}) -> NoteJob {
        NoteJob(store: s, writers: { _ in writers }, count: { [self] in tokens($0) }, lastFinal: { final }, stepPending: { pending }, onWritten: written)
    }

    // MARK: Written in order

    func testTheNotesFormAPrefixOfTheTimelineOneExchangeAtATimeWhileCIsUnknown() async throws {
        let s = try await store(rows: 4)
        let w = Writer { _ in Writer.note() }
        var calls = 0
        let j = job(s, [w], written: { calls += 1 })
        let worked = await j.run(stop: IdleStop())
        XCTAssertTrue(worked)
        let entries = try await s.entries()
        XCTAssertEqual(entries.map(\.firstSeq), [1, 3, 5, 7])
        XCTAssertEqual(entries.map(\.lastSeq), [2, 4, 6, 8])
        XCTAssertTrue(entries.allSatisfy { $0.level == .note && $0.model == "model.gguf" })
        let noted = try await s.lastNotedSeq()
        XCTAssertEqual(noted, 8)
        XCTAssertEqual(calls, 4)
        let more = await j.hasWork()
        XCTAssertFalse(more)
    }

    func testEachRequestCarriesTheFixedPromptTheSourceAndTheBoundDerivedFromTheSource() async throws {
        let s = try await store(rows: 1)
        let w = Writer { _ in Writer.note() }
        _ = await job(s, [w]).run(stop: IdleStop())
        let r = try XCTUnwrap(w.requests.first)
        XCTAssertEqual(r.system, CompactionJob.systemPrompt)
        XCTAssertTrue(r.user.hasPrefix("Conversation:\nUser: question word0x0"))
        let src = r.user.replacingOccurrences(of: "Conversation:\n", with: "")
        XCTAssertEqual(r.maxTokens, tokens(src) + tokens(CompactionJob.framing), "the generation limit is the source's size plus the form the output is written in")
    }

    func testTheNewestExchangeWaitsForItsReplyToBeFinal() async throws {
        let s = try await store(rows: 3)
        let w = Writer { _ in Writer.note() }
        _ = await job(s, [w], final: false).run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map(\.lastSeq), [2, 4], "the last exchange is not noted before its reply is final")
    }

    func testNothingStartsWhileAStepHoldsTheSecondPlace() async throws {
        let s = try await store(rows: 2)
        let w = Writer { _ in Writer.note() }
        let j = job(s, [w], pending: true)
        let work = await j.hasWork()
        XCTAssertFalse(work)
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(w.requests.isEmpty)
    }

    func testAChunkNeverCrossesAResetMarker() async throws {
        let s = try await store(rows: 2)
        try await s.append(TimelineTurn(seq: 5, id: UUID(), ts: t0.addingTimeInterval(5), role: .reset, text: ""))
        try await s.append(TimelineTurn(seq: 6, id: UUID(), ts: t0.addingTimeInterval(6), role: .user, text: "after the reset one two three"))
        try await s.append(TimelineTurn(seq: 7, id: UUID(), ts: t0.addingTimeInterval(7), role: .assistant, text: "reply one two three four"))
        let w = Writer { _ in Writer.note() }
        let j = job(s, [w])
        j.discardProgress()
        // c is known and large: the chunk is still cut at the marker.
        try await s.setMetaValue(NoteChunkSize.key(model: "model.gguf"), "100000")
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 4], [6, 7]])
    }

    /// c04-lookup (local): an exchange cut inside its fact lines that is the last of its run (a Reset marker follows) has no exchange to join it. It must not wait for ever
    /// with every note after it blocked: it is noted with its whole sentences.
    func testAnExchangeCutInsideItsFactLinesAtTheEndOfARunIsNotedAndTheNotesAfterTheMarkerFollow() async throws {
        let s = try await store(rows: 2)
        try await s.append(TimelineTurn(seq: 5, id: UUID(), ts: t0.addingTimeInterval(5), role: .reset, text: ""))
        try await s.append(TimelineTurn(seq: 6, id: UUID(), ts: t0.addingTimeInterval(6), role: .user, text: "after the reset one two three"))
        try await s.append(TimelineTurn(seq: 7, id: UUID(), ts: t0.addingTimeInterval(7), role: .assistant, text: "reply one two three four"))
        var n = 0
        let w = Writer { _ in n += 1; return n == 1 ? .written(NoteOutput(text: "NOTE: One whole sentence.\nFACTS:\n- a fa", finished: false, tokens: nil)) : Writer.note() }
        let j = job(s, [w])
        j.discardProgress()
        try await s.setMetaValue(NoteChunkSize.key(model: "model.gguf"), "100000")
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 4], [6, 7]], "both runs are noted, the first with its whole sentences")
        XCTAssertEqual(e.first?.text, "One whole sentence.")
    }

    // MARK: Facts

    func testFactsAreSavedWithTheirSourceRowAndDeDuplicated() async throws {
        let s = try await store(rows: 2)
        try await s.append(TimelineTurn(seq: 5, id: UUID(), ts: t0.addingTimeInterval(5), role: .user, text: "my name is Dana"))
        try await s.append(TimelineTurn(seq: 6, id: UUID(), ts: t0.addingTimeInterval(6), role: .assistant, text: "Nice to meet you"))
        var n = 0
        let w = Writer { _ in n += 1; return Writer.note("The user gave a name.", facts: n == 3 ? ["my name is Dana", "My name is Dana!"] : []) }
        _ = await job(s, [w]).run(stop: IdleStop())
        let f = try await s.facts()
        XCTAssertEqual(f.map(\.text), ["my name is Dana"], "a line that matches a stored fact is dropped")
        XCTAssertEqual(f.first?.sourceSeq, 5, "the fact keeps the row it was said in")
    }

    // MARK: Rejections and their remedies

    func testARejectedNoteSavesNothingAndTheSamePassRetriesWithOneMoreExchangeWhenItWasTooShort() async throws {
        let s = try await store(rows: 4, exchangeWords: 3)
        // A note of ten words is never shorter than an exchange of ten tokens, but is shorter than two.
        let w = Writer { _ in Writer.note("one two three four five six seven eight nine ten") }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(j.rejections["notShorter"], 1, "the single exchange was refused once and nothing was saved for it")
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 4], [5, 8]], "the same pass took one more exchange and passed, and c then held two, with no new turn")
        XCTAssertEqual(j.chunkSize(model: "model.gguf")?.learned, w.requests.last.map { tokens($0.user.replacingOccurrences(of: "Conversation:\n", with: "")) })
    }

    func testAChunkOfSeveralExchangesThatFailsAContentCheckIsSplitIntoSingleExchanges() async throws {
        let s = try await store(rows: 3)
        try await s.setMetaValue(NoteChunkSize.key(model: "model.gguf"), "100000")
        var calls = 0
        let w = Writer { _ in calls += 1; return calls == 1 ? Writer.note("It was 99 degrees.") : Writer.note() }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(j.rejections["numberNotInSource"], 1)
        let e = try await s.entries()
        XCTAssertEqual(e.first.map { [$0.firstSeq, $0.lastSeq] }, [1, 2], "split into its single exchanges")
        XCTAssertEqual(e.last?.lastSeq, 6, "and the rest follows")
    }

    func testASingleExchangeWhoseFactLinesFailTheNumberCheckKeepsItsNoteWithoutThoseLines() async throws {
        let s = try await store(rows: 1)
        let w = Writer { _ in Writer.note("A short note.", facts: ["It was 99 degrees.", "Dana asked a question"]) }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, 1, "the same answer is not asked for again")
        XCTAssertEqual(j.rejections["numberNotInSource"], 1)
        let e = try await s.entries()
        XCTAssertEqual(e.map(\.text), ["A short note."])
        let f = try await s.facts()
        XCTAssertEqual(f.map(\.text), ["Dana asked a question"])
        XCTAssertEqual(j.chunkSize(model: "model.gguf")?.learned, nil, "an exchange carried by the job is not a source the writer passed with")
    }

    func testASingleExchangeAtTheHeadOfAClosedRunIsCarriedWhenItsNoteIsNotShorter() async throws {
        let s = try await store(rows: 1, exchangeWords: 3)
        // A Reset marker closes the run: no exchange will ever join the first one; two more exchanges follow the marker.
        try await s.append(TimelineTurn(seq: 3, id: UUID(), ts: t0.addingTimeInterval(3), role: .reset, text: ""))
        for i in 0..<2 {
            let seq = Int64(4 + i * 2)
            try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq)), role: .user, text: "question later\(i) one two three"))
            try await s.append(TimelineTurn(seq: seq + 1, id: UUID(), ts: t0.addingTimeInterval(Double(seq + 1)), role: .assistant, text: "answer later\(i) one two three"))
        }
        let w = Writer { r in r.user.contains("word0x0") ? Writer.note("one two three four five six seven eight nine ten") : Writer.note("short.") }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertTrue(e.contains { $0.firstSeq == 1 && $0.lastSeq == 2 && $0.text.hasPrefix("User:") }, "the exchange that can never grow is stored as its own text")
        XCTAssertTrue(e.contains { $0.firstSeq == 4 }, "the exchanges after the marker are noted: the job went on")
    }

    func testASingleExchangeThatNeverGetsShorterAfterItsPairFailedIsCarriedNotRetried() async throws {
        let s = try await store(rows: 4, exchangeWords: 3)
        // Alone the note is longer than the exchange; beside the next exchange it parrots a number the source lacks.
        let w = Writer { r in r.user.components(separatedBy: "User:").count - 1 >= 2 ? Writer.note("It was 99 degrees.") : Writer.note("one two three four five six seven eight nine ten") }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())   // the pass ends when the exchange comes back refused; the next break asks once more and carries it
        _ = await j.run(stop: IdleStop())
        let before = w.requests.count
        let e = try await s.entries()
        XCTAssertTrue(e.contains { $0.firstSeq == 1 && $0.lastSeq == 2 && $0.text.hasPrefix("User:") }, "the first exchange is stored as its own text")
        _ = await j.run(stop: IdleStop())
        XCTAssertFalse(w.requests.dropFirst(before).contains { $0.user.contains("word0x0") }, "nothing is asked again for the exchange that was carried")
    }

    func testASingleExchangeWhoseNoteFailsTheNumberCheckIsCarriedAsItsOwnText() async throws {
        let s = try await store(rows: 2)
        let w = Writer { _ in Writer.note("It was 99 degrees.") }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, 2, "one request for each exchange, none repeated")
        let e = try await s.entries()
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 2], [3, 4]])
        XCTAssertTrue(e[0].text.hasPrefix("User: question word0x0"))
        XCTAssertTrue(e[0].text.contains("Assistant: answer word0x0") && e[0].text.hasSuffix("word0x5"))
        XCTAssertFalse(e.contains { $0.text.contains("99") })
        let more = await j.hasWork()
        XCTAssertFalse(more)
    }

    /// c04-lookup (03:32): rows 310-311 (22 tokens, "A line for the long fact." / "Noted.") and the two exchanges 310-313 (70 tokens) were both refused `notShorter`
    /// (the output was cut inside its fact lines) and the pass went single, joined, single, joined: 356 passes, 713 rejections, covered through row 308 for
    /// seven minutes. A refused joined chunk takes one more exchange; the third exchange gives a source the output fits in.
    func testARefusedJoinedChunkTakesOneMoreExchangeInsteadOfGoingBackToTheSingle() async throws {
        let s = try await store(rows: 4)
        let cut = NoteWriteResult.written(NoteOutput(text: "NOTE: A note that runs on.\nFACTS:\n- a fa", finished: false, tokens: nil))
        let w = Writer { r in r.user.contains("word2x0") ? Writer.note() : cut }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.first.map { [$0.firstSeq, $0.lastSeq] }, [1, 6], "the single, then two, then three exchanges were asked for")
        XCTAssertEqual(w.requests.prefix(3).map { tokens($0.user) }.sorted(), w.requests.prefix(3).map { tokens($0.user) }, "each request is longer than the one before")
        XCTAssertLessThan(w.requests.count, 8, "no pass repeats a refused chunk")
    }

    func testAnOutputCutOffByTheBoundKeepsWholeSentencesOrIsRejected() async throws {
        let s = try await store(rows: 1)
        let w = Writer { _ in .written(NoteOutput(text: "NOTE: Short one. And a cut", finished: false, tokens: nil)) }
        _ = await job(s, [w]).run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map(\.text), ["Short one."])
    }

    // MARK: c

    func testCRisesWithTheLargestAcceptedSourceIsSavedAndUsedAfterARestart() async throws {
        let s = try await store(rows: 6, exchangeWords: 5)
        let w = Writer { _ in Writer.note() }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        let learned = try XCTUnwrap(j.chunkSize(model: "model.gguf")?.learned)
        let stored = await s.metaValue(NoteChunkSize.key(model: "model.gguf"))
        XCTAssertEqual(stored, String(learned))
        // After a restart the job knows c: a backlog of five exchanges is cut into chunks of at most c.
        for i in 6..<11 {
            let seq = Int64(i * 2 + 1)
            let body = (0..<5).map { "word\(i)x\($0)" }.joined(separator: " ")
            try await s.append(TimelineTurn(seq: seq, id: UUID(), ts: t0.addingTimeInterval(Double(seq)), role: .user, text: "question \(body)"))
            try await s.append(TimelineTurn(seq: seq + 1, id: UUID(), ts: t0.addingTimeInterval(Double(seq + 1)), role: .assistant, text: "answer \(body)"))
        }
        let w2 = Writer { _ in Writer.note() }
        _ = await job(s, [w2]).run(stop: IdleStop())
        for r in w2.requests { XCTAssertLessThanOrEqual(tokens(r.user.replacingOccurrences(of: "Conversation:\n", with: "")), learned + 0, "no chunk is above c") }
        let e = try await s.entries()
        XCTAssertEqual(e.last?.lastSeq, 22)
    }

    func testACatalogModelStartsAtItsCalibratedC() async throws {
        let s = try await store(rows: 5, exchangeWords: 5)
        let w = Writer { _ in Writer.note() }
        w.calibratedChunk = 100000
        _ = await job(s, [w]).run(stop: IdleStop())
        XCTAssertEqual(w.requests.count, 1, "one chunk holds the whole backlog")
        let e = try await s.entries()
        XCTAssertEqual(e.map { [$0.firstSeq, $0.lastSeq] }, [[1, 10]])
    }

    // MARK: Stops, the remote writer and its fallback

    func testAStoppedJobSavesNothingAndTheNextBreakStartsAgain() async throws {
        let s = try await store(rows: 2)
        var stopNow = true
        let w = Writer { _ in stopNow ? .stopped : Writer.note() }
        let j = job(s, [w])
        _ = await j.run(stop: IdleStop())
        var e = try await s.entries()
        XCTAssertTrue(e.isEmpty)
        stopNow = false
        _ = await j.run(stop: IdleStop())
        e = try await s.entries()
        XCTAssertEqual(e.count, 2)
    }

    func testTheRemoteModelWritesTheNoteAndTheLocalOneDoesNotRun() async throws {
        let s = try await store(rows: 1)
        let remote = Writer(route: "remote", model: "remote:big") { _ in Writer.note("Remote wrote this.") }
        let local = Writer { _ in Writer.note("Local wrote this.") }
        _ = await job(s, [remote, local]).run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map(\.text), ["Remote wrote this."]); XCTAssertEqual(e.first?.model, "remote:big")
        XCTAssertTrue(local.requests.isEmpty)
    }

    func testAFailedRemoteRequestFallsBackToTheLocalModelWithTheSameRequest() async throws {
        let s = try await store(rows: 1)
        let remote = Writer(route: "remote", model: "remote:big") { _ in .failed("HTTP 503") }
        let local = Writer { _ in Writer.note("Local wrote this.") }
        let j = job(s, [remote, local])
        _ = await j.run(stop: IdleStop())
        let e = try await s.entries()
        XCTAssertEqual(e.map(\.text), ["Local wrote this."]); XCTAssertEqual(e.first?.model, "model.gguf")
        XCTAssertEqual(remote.requests, local.requests, "the same prompt and source")
        XCTAssertEqual(j.failures, 1)
    }

    func testTheWriterFollowsTheRouteThatAnsweredTheExchanges() async throws {
        let s = try await store(rows: 1)
        try await s.append(TimelineTurn(seq: 3, id: UUID(), ts: t0.addingTimeInterval(3), role: .user, text: "second question words here"))
        try await s.append(TimelineTurn(seq: 4, id: UUID(), ts: t0.addingTimeInterval(4), role: .assistant, text: "second answer words here", meta: TurnMeta(route: "remote")))
        var asked: [String?] = []
        let w = Writer { _ in Writer.note() }
        let j = NoteJob(store: s, writers: { asked.append($0); return [w] }, count: { [self] in tokens($0) }, lastFinal: { true })
        _ = await j.run(stop: IdleStop())
        XCTAssertTrue(asked.contains(where: { $0 == nil }), "the probe for c asks with no route")
        XCTAssertEqual(asked.compactMap { $0 }, ["remote"], "the exchange whose reply the remote model gave goes to the remote model; the one with no route says nothing")
    }

    func testWithNoWriterThereIsNoWork() async throws {
        let s = try await store(rows: 1)
        let j = job(s, [])
        let work = await j.hasWork()
        XCTAssertFalse(work)
    }

    // MARK: The remote request

    func testTheRemoteWriterReadsTheWholeAnswerAndItsFinishReason() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk(" A short ")), .send(LoopbackServer.chunk("note.\nFACTS:\n- none", finish: "stop")),
                        .send("data: [DONE]\r\n\r\n"), .close]
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base; cfg.modelName = "big"; cfg.timeoutSeconds = 5
        let writer = RemoteNoteWriter(config: { cfg }, thinkingOff: { true }, window: { 4096 })
        let result = await writer.write(NoteRequest(system: "SYS", user: "Conversation:\nUser: hi", maxTokens: 77), stop: IdleStop())
        guard case .written(let out) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(out.text, "NOTE: A short note.\nFACTS:\n- none"); XCTAssertTrue(out.finished)
        let req = try XCTUnwrap(server.requests.first)
        let body = try XCTUnwrap(req.components(separatedBy: "\r\n\r\n").last?.data(using: .utf8))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(obj["max_tokens"] as? Int, 77)
        XCTAssertEqual(obj["temperature"] as? Double, 0, "the lowest temperature")
        XCTAssertNil(obj["tools"])
        let messages = try XCTUnwrap(obj["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.map { $0["role"] as? String }, ["system", "user", "assistant"], "a llama.cpp server continues the begun answer")
        XCTAssertEqual(messages[0]["content"] as? String, "SYS")
        XCTAssertEqual(messages[2]["content"] as? String, "NOTE:")
    }

    private func continuedWriter(first: String, second: String) async throws -> (RemoteNoteWriter, LoopbackServer) {
        let server = try LoopbackServer()
        try await server.start()
        let a: [LoopbackServer.Step] = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk(first, finish: "stop")), .send("data: [DONE]\r\n\r\n"), .close]
        let b: [LoopbackServer.Step] = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk(second, finish: "stop")), .send("data: [DONE]\r\n\r\n"), .close]
        server.stepsFor = { $0.contains("FACTS:") ? b : a }
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base; cfg.modelName = "big"; cfg.timeoutSeconds = 5
        return (RemoteNoteWriter(config: { cfg }, thinkingOff: { true }, window: { 4096 }), server)
    }

    func testTheRemoteWriterAsksForTheFactsWhenTheNoteCameWithoutThem() async throws {
        let (writer, server) = try await continuedWriter(first: " A short note.", second: "my locker is 4417")
        defer { server.stop() }
        let result = await writer.write(NoteRequest(system: "SYS", user: "Conversation:\nUser: my locker is 4417", maxTokens: 77, facts: true), stop: IdleStop())
        guard case .written(let out) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(out.text, "NOTE: A short note.\nFACTS:\n- my locker is 4417")
        XCTAssertEqual(server.requests.count, 2)
        let body = try XCTUnwrap(server.requests[1].components(separatedBy: "\r\n\r\n").last?.data(using: .utf8))
        let messages = try XCTUnwrap((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.last?["role"] as? String, "assistant")
        XCTAssertEqual(messages.last?["content"] as? String, "NOTE: A short note.\nFACTS:\n- ")
        let parsed = try CompactionJob.parse(out.text, finished: out.finished).get()
        XCTAssertEqual(parsed.facts, ["my locker is 4417"])
    }

    func testTheRemoteWriterTakesNoneAsTheFacts() async throws {
        let (writer, server) = try await continuedWriter(first: " A short note.", second: "none")
        defer { server.stop() }
        guard case .written(let out) = await writer.write(NoteRequest(system: "SYS", user: "u", maxTokens: 77, facts: true), stop: IdleStop()) else { return XCTFail("no answer") }
        XCTAssertEqual(try CompactionJob.parse(out.text, finished: out.finished).get().facts, [])
        XCTAssertEqual(try CompactionJob.parse(out.text, finished: out.finished).get().note, "A short note.")
    }

    func testARequestThatKeepsNoFactsIsNeverContinued() async throws {
        let (writer, server) = try await continuedWriter(first: " A short summary.", second: "never asked")
        defer { server.stop() }
        guard case .written(let out) = await writer.write(NoteRequest(system: "SYS", user: "u", maxTokens: 77), stop: IdleStop()) else { return XCTFail("no answer") }
        XCTAssertEqual(out.text, "NOTE: A short summary.")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testTheRemoteWriterMakesOneRequestWhenTheFactsAreThere() async throws {
        let (writer, server) = try await continuedWriter(first: " A short note.\nFACTS:\n- a fact", second: "never asked")
        defer { server.stop() }
        guard case .written(let out) = await writer.write(NoteRequest(system: "SYS", user: "u", maxTokens: 77, facts: true), stop: IdleStop()) else { return XCTFail("no answer") }
        XCTAssertEqual(out.text, "NOTE: A short note.\nFACTS:\n- a fact")
        XCTAssertEqual(server.requests.count, 1)
    }

    func testTheRemoteWriterReportsALengthCutAndAServerError() async throws {
        let server = try LoopbackServer()
        try await server.start()
        defer { server.stop() }
        var cfg = RemoteServerConfig()
        cfg.baseURL = server.base; cfg.timeoutSeconds = 5
        let writer = RemoteNoteWriter(config: { cfg }, thinkingOff: { true }, window: { 4096 })
        server.steps = [.send(LoopbackServer.head()), .send(LoopbackServer.chunk("NOTE: Cut off", finish: "length")), .send("data: [DONE]\r\n\r\n"), .close]
        if case .written(let out) = await writer.write(NoteRequest(system: "s", user: "u", maxTokens: 3), stop: IdleStop()) { XCTAssertFalse(out.finished) } else { XCTFail("no answer") }
        server.steps = [.send(LoopbackServer.head("503 Service Unavailable", type: "application/json")), .send("{\"error\":{\"message\":\"busy\"}}"), .close]
        if case .failed = await writer.write(NoteRequest(system: "s", user: "u", maxTokens: 3), stop: IdleStop()) {} else { XCTFail("expected a failure") }
    }
}
