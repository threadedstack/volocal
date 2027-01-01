import XCTest
@testable import Volocal

// target: sim (the reflection step over a fake request and a temporary store: no model, audio, thermal, lock or performance dependency)
/// The reflection step (spec section K): when there is work, what the events are, the cut, and what a reply changes.
@MainActor
final class ReflectionJobTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() { for d in dirs { try? FileManager.default.removeItem(at: d) } }
    private let tz = TimeZone(identifier: "America/Chicago")!
    private func at(_ m: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(m) * 60) }
    private func store() -> PerceptionStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("reflection-\(UUID().uuidString)")
        dirs.append(d); return PerceptionStore(fileURL: d.appendingPathComponent("perception.json"))
    }
    private func turn(_ seq: Int64, _ role: TimelineTurn.Role, _ text: String, _ m: Int) -> TimelineTurn {
        TimelineTurn(seq: seq, id: UUID(), ts: at(m), role: role, text: text)
    }
    private func words(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }

    // MARK: Has work

    func testThereIsWorkOnlyForSomethingNewAfterTheLastReflectionOnceTheExchangeEnded() {
        let s = store()
        XCTAssertFalse(ReflectionPlan.hasWork(store: s, turns: [], exchangeEnded: true), "nothing happened")
        let turns = [turn(1, .user, "hi", 1), turn(2, .assistant, "hello", 2)]
        XCTAssertTrue(ReflectionPlan.hasWork(store: s, turns: turns, exchangeEnded: true))
        XCTAssertFalse(ReflectionPlan.hasWork(store: s, turns: turns, exchangeEnded: false), "the exchange has not ended")
        s.reflected(.init(), at: at(3), timeZone: tz)
        XCTAssertFalse(ReflectionPlan.hasWork(store: s, turns: turns, exchangeEnded: true), "all of it is before the last reflection")
        s.acted(.looked, at: at(4))
        XCTAssertTrue(ReflectionPlan.hasWork(store: s, turns: turns, exchangeEnded: true), "a new act")
        s.reflected(.init(), at: at(5), timeZone: tz)
        s.overheard("a line", speaker: "Lance", at: at(6))
        XCTAssertTrue(ReflectionPlan.hasWork(store: s, turns: turns, exchangeEnded: true), "a new overheard line")
        XCTAssertTrue(ReflectionPlan.hasWork(store: store(), turns: [turn(3, .user, "x", 1)], exchangeEnded: true), "a new user row")
        XCTAssertFalse(ReflectionPlan.hasWork(store: store(), turns: [turn(3, .tool, "x", 1)], exchangeEnded: true), "a tool row is no exchange")
    }

    // MARK: Events

    func testTheEventsAreTheRowsTheOverheardLinesAndTheActsInTimeOrder() {
        let s = store()
        s.reflected(.init(), at: at(0), timeZone: tz)
        s.overheard("Dinner at six", speaker: "Sam", at: at(2))
        s.acted(.face("curious"), at: at(3))
        let e = ReflectionPlan.events(store: s, turns: [turn(1, .user, "hello", 1), turn(2, .assistant, "hi there", 4)])
        XCTAssertEqual(e, [.user(at(1), "hello"), .overheard(at(2), speaker: "Sam", "Dinner at six"), .act(at(3), .face("curious"), .pending), .assistant(at(4), "hi there")])
    }

    func testNothingAfterTheStartOfTheReflectionIsInItAndSoItIsTheNextOnes() {
        let s = store()
        s.acted(.looked, at: at(7))
        let turns = [turn(1, .user, "before", 5), turn(2, .user, "after", 8)]
        XCTAssertEqual(ReflectionPlan.events(store: s, turns: turns, upTo: at(6)), [.user(at(5), "before")])
        XCTAssertEqual(ReflectionPlan.events(store: s, turns: turns, upTo: at(8)).count, 3)
    }

    func testRowsBeforeTheLastReflectionAreLeftOut() {
        let s = store()
        s.reflected(.init(), at: at(5), timeZone: tz)
        XCTAssertEqual(ReflectionPlan.events(store: s, turns: [turn(1, .user, "old", 4), turn(2, .user, "new", 6)]), [.user(at(6), "new")])
    }

    func testAnAssistantRowThatIsASpokenActIsLeftOutAndTheActStays() {
        let s = store()
        s.acted(.said("Your tea is  ready.\n"), at: at(2))
        let e = ReflectionPlan.events(store: s, turns: [turn(1, .user, "hello", 1), turn(2, .assistant, "Your tea is ready.", 2), turn(3, .assistant, "Anything else?", 3)])
        XCTAssertEqual(e, [.user(at(1), "hello"), .act(at(2), .said("Your tea is  ready.\n"), .pending), .assistant(at(3), "Anything else?")])
    }

    func testOneSpokenActCoversOneRowOnly() {
        let s = store()
        s.acted(.said("Good morning."), at: at(2))
        let e = ReflectionPlan.events(store: s, turns: [turn(1, .assistant, "Good morning.", 2), turn(2, .assistant, "Good morning.", 3)])
        XCTAssertEqual(e.filter { if case .assistant = $0 { return true } else { return false } }.count, 1)
    }

    // MARK: Cut

    func testTheOldestEventsGoFirstAndTheMemoryAndAgendaStay() {
        let events: [ReflectionPrompt.Event] = (0..<20).map { .user(at($0), "line number \($0) with some words") }
        let agenda = [SituationReport.AgendaItem(what: "call mum", when: "Sunday")]
        let whole = ReflectionPlan.fit(now: at(30), memory: "Known facts:\n- a fact", agenda: agenda, events: events, window: 100_000, timeZone: tz, count: words)!
        XCTAssertEqual(whole.dropped, 0)
        XCTAssertEqual(whole.events, events)
        let need = words(ReflectionPrompt.systemPrompt) + 2 * words(whole.user) + words(ReflectionPlan.framing)
        let cut = ReflectionPlan.fit(now: at(30), memory: "Known facts:\n- a fact", agenda: agenda, events: events, window: need - 20, timeZone: tz, count: words)!
        XCTAssertGreaterThan(cut.dropped, 0)
        XCTAssertEqual(cut.events, Array(events.dropFirst(cut.dropped)), "the newest events stay")
        XCTAssertTrue(cut.user.contains("Known facts:\n- a fact") && cut.user.contains("call mum"))
        XCTAssertLessThan(words(ReflectionPrompt.systemPrompt) + words(cut.user) + cut.maxTokens, need - 20)
        // One fewer dropped would not have fit.
        let less = ReflectionPrompt.userMessage(now: at(30), memory: "Known facts:\n- a fact", agenda: agenda, events: Array(events.dropFirst(cut.dropped - 1)), timeZone: tz)
        XCTAssertGreaterThanOrEqual(words(ReflectionPrompt.systemPrompt) + 2 * words(less) + words(ReflectionPlan.framing), need - 20)
    }

    func testNothingIsSentWhenTheMemoryAloneDoesNotFit() {
        XCTAssertNil(ReflectionPlan.fit(now: at(1), memory: String(repeating: "word ", count: 500), agenda: [], events: [], window: 300, timeZone: tz, count: words))
    }

    // MARK: The job

    private struct Rig {
        var job: ReflectionJob
        var sent: Box
        var saved: Box
        final class Box { var messages: [[ChatMessage]] = []; var lines: [[(text: String, sourceSeq: Int64, ts: Date)]] = [] }
    }
    private func rig(store s: PerceptionStore, turns: [TimelineTurn], reply: String?, mode: Bool = true, base: String = "http://100.119.72.125:8080/v1", ended: Bool = true) -> Rig {
        let sent = Rig.Box(), saved = Rig.Box()
        var cfg = RemoteServerConfig(); cfg.baseURL = base; cfg.modelName = "local"
        let job = ReflectionJob(store: s, enabled: { mode }, config: { cfg }, window: { 100_000 }, count: words, exchangeEnded: { ended }, memory: { "Known facts:\n- likes tea" },
                                turnsSince: { since in turns.filter { since == nil || $0.ts > since! } },
                                saveFacts: { lines in saved.lines.append(lines); return lines.map(\.text) },
                                complete: { m, _, _ in
                                    sent.messages.append(m)
                                    guard let reply else { throw RemoteError.truncated }
                                    return NoteOutput(text: reply, finished: true, tokens: nil)
                                }, now: { self.at(10) })
        return Rig(job: job, sent: sent, saved: saved)
    }
    private let good = #"{"intentions": [{"what": "ask about the trip", "when": "Friday evening", "why": "they mentioned it"}], "facts": ["Lance likes tea", "Lance has a dog"], "questions_i_am_curious_about": ["the dog's name"]}"#

    func testAParsedAnswerReplacesTheAgendaAndSavesTheFacts() async {
        let s = store()
        let r = rig(store: s, turns: [turn(1, .user, "I have a dog", 1)], reply: good)
        let o = await r.job.reflect()
        XCTAssertTrue(o.sent && o.parsed)
        XCTAssertEqual(s.agendaItems, [.init(what: "ask about the trip", when: "Friday evening")])
        XCTAssertEqual(s.snapshot.lastReflection, at(10))
        XCTAssertEqual(r.saved.lines.first?.map(\.text), ["Lance likes tea", "Lance has a dog"])
        XCTAssertEqual(r.saved.lines.first?.first?.sourceSeq, 1)
        let m = r.sent.messages[0]
        XCTAssertEqual(m.map(\.role), [.system, .user])
        XCTAssertEqual(m[0].content, ReflectionPrompt.systemPrompt)
        XCTAssertTrue(m[1].content.hasPrefix("Now:") && m[1].content.contains("Known facts:\n- likes tea") && m[1].content.contains("User: I have a dog"))
    }

    func testAnAnswerThatDoesNotParseChangesNothing() async {
        let s = store()
        s.reflected(.init(intentions: [.init(what: "keep", when: "soon", why: "")]), at: at(2), timeZone: tz)
        let r = rig(store: s, turns: [turn(1, .user, "hello", 5)], reply: "I think you should relax.")
        let o = await r.job.reflect()
        XCTAssertTrue(o.sent); XCTAssertFalse(o.parsed)
        XCTAssertEqual(s.agendaItems, [.init(what: "keep", when: "soon")])
        XCTAssertEqual(s.snapshot.lastReflection, at(2))
        XCTAssertTrue(r.saved.lines.isEmpty)
        let ran = await r.job.run(stop: IdleStop())
        XCTAssertFalse(ran, "a run that changed nothing reports so")
    }

    func testAFailedRequestChangesNothing() async {
        let s = store()
        let r = rig(store: s, turns: [turn(1, .user, "hello", 1)], reply: nil)
        let o = await r.job.reflect()
        XCTAssertTrue(o.sent); XCTAssertFalse(o.parsed); XCTAssertNotNil(o.problem)
        XCTAssertNil(s.snapshot.lastReflection)
    }

    func testNothingIsSentOutsidePerceptionModeOrWithABadServer() async {
        let off = rig(store: store(), turns: [turn(1, .user, "hello", 1)], reply: good, mode: false)
        let a = await off.job.reflect()
        XCTAssertFalse(a.sent)
        let hasOff = await off.job.hasWork()
        XCTAssertFalse(hasOff)
        let bad = rig(store: store(), turns: [turn(1, .user, "hello", 1)], reply: good, base: "")
        let b = await bad.job.reflect()
        XCTAssertFalse(b.sent)
        let hasBad = await bad.job.hasWork()
        XCTAssertFalse(hasBad)
        XCTAssertTrue(off.sent.messages.isEmpty && bad.sent.messages.isEmpty)
    }

    func testTheJobHasWorkInTheBreakAndNotBeforeTheExchangeEnded() async {
        let s = store()
        let during = rig(store: s, turns: [turn(1, .user, "hello", 1)], reply: good, ended: false)
        let d = await during.job.hasWork()
        XCTAssertFalse(d)
        let after = rig(store: s, turns: [turn(1, .user, "hello", 1)], reply: good)
        let a = await after.job.hasWork()
        XCTAssertTrue(a)
        let ran = await after.job.run(stop: IdleStop())
        XCTAssertTrue(ran)
        let again = await after.job.hasWork()
        XCTAssertFalse(again, "the reflection is the new read point")
    }

    func testTheJobRunsAfterTheNoteJobAndWithoutTheChatModel() {
        let j = rig(store: store(), turns: [], reply: nil).job
        XCTAssertGreaterThan(j.order, 30)
        XCTAssertLessThan(j.order, IdleWork.rollupOrder)
        XCTAssertFalse(j.usesChatModel)
    }
}
