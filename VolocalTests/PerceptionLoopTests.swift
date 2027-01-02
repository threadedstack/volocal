import XCTest
@testable import Volocal

// target: sim (the loop's pure decisions and the job against a temp-file store with fed closures: no model, audio, thermal, lock or performance dependency)
/// The perception loop (spec section K): when a report is due, the quiet/speech decision on a token stream, the repeat and back-off rules, the stop
/// phrases and how the user's turns settle the companion's acts.
@MainActor
final class PerceptionLoopTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() { for d in dirs { try? FileManager.default.removeItem(at: d) } }
    private func store() -> PerceptionStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("loop-\(UUID().uuidString)")
        dirs.append(d); return PerceptionStore(fileURL: d.appendingPathComponent("perception.json"))
    }
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func act(_ kind: PerceptionStore.Act.Kind, _ outcome: SituationReport.Act.Outcome, at: Date) -> PerceptionStore.Act {
        PerceptionStore.Act(time: at, kind: kind, outcome: outcome)
    }

    // MARK: Has work

    func testAReportIsDueOnAnEventOrAfterTheIntervalAndNeverWhileOneIsInFlightOrOutsidePerceptionMode() {
        func w(mode: Bool = true, remote: Bool = true, flight: Bool = false, event: Bool = false, since: TimeInterval? = 10) -> Bool {
            PerceptionLoop.hasWork(modeOn: mode, remoteValid: remote, inFlight: flight, eventPending: event, now: t0, lastReport: since.map { t0.addingTimeInterval(-$0) })
        }
        XCTAssertFalse(w(), "10 s since the last report and no event")
        XCTAssertTrue(w(since: 60), "the interval has passed")
        XCTAssertTrue(w(since: nil), "no report yet")
        XCTAssertTrue(w(event: true))
        XCTAssertFalse(w(mode: false, event: true, since: 600))
        XCTAssertFalse(w(remote: false, event: true))
        XCTAssertFalse(w(flight: true, event: true, since: 600))
    }

    // MARK: The gate

    private func run(_ tokens: [String], said: [String] = [], suppressed: Bool = false) -> (ProactiveGate.Verdict, ProactiveGate.Verdict, Int?) {
        var g = ProactiveGate(saidToday: said.map(PerceptionLoop.normalize), suppressed: suppressed)
        var decidedAt: Int?
        for (i, t) in tokens.enumerated() where g.feed(t) != .undecided && decidedAt == nil { decidedAt = i }
        let during = g.verdict
        return (during, g.finish(), decidedAt)
    }

    func testQuietSplitAcrossTokensIsQuietOnceItIsComplete() {
        let (during, end, at) = run(["[qu", "ie", "t]"])
        XCTAssertEqual(during, .quiet(.quiet)); XCTAssertEqual(end, .quiet(.quiet)); XCTAssertEqual(at, 2)
        XCTAssertEqual(run(["  ", "[quiet]"]).0, .quiet(.quiet))
        XCTAssertEqual(run(["[quiet] and more words"]).0, .quiet(.quiet))
        XCTAssertEqual(run(["[mood:calm:2]", "[quiet]"]).0, .quiet(.quiet), "a tag in front does not hide it")
    }

    func testSpeechIsDecidedAtTheFirstWordAndTheHeldTokensAreTheWholeStart() {
        let (during, _, at) = run(["[mood:", "curious:3]", " Hey", ", you", " there"])
        XCTAssertEqual(during, .speech); XCTAssertEqual(at, 2, "undecided through the tag, decided by the first word")
        XCTAssertEqual(run(["[", "q", "x"]).0, .speech, "a bracket that stops being [quiet] is speech")
    }

    func testAMoodTagAloneIsASilentFaceChangeAndNothingAtAllIsQuiet() {
        let (during, end, _) = run(["[mood:", "curious:3]"])
        XCTAssertEqual(during, .undecided); XCTAssertEqual(end, .speech)
        XCTAssertEqual(run([]).1, .quiet(.empty))
        XCTAssertEqual(run(["  \n"]).1, .quiet(.empty))
        XCTAssertEqual(run(["[quiet"]).1, .quiet(.empty), "an unfinished quiet marker is not speech")
        XCTAssertEqual(run(["[mood:", "calm:2]"], suppressed: true).1, .speech, "backing off silences words, not the face")
    }

    func testALineEqualToOneSaidTodayIsQuietAnyCaseAndSpacingButAPrefixOfItIsSpeech() {
        let said = ["Welcome back, how did it go?"]
        let (during, end, _) = run(["[mood:happy:2] welcome", " BACK,", "  how did", " it go?"], said: said)
        XCTAssertEqual(during, .undecided, "held while it is still the start of a said line"); XCTAssertEqual(end, .quiet(.repeated))
        XCTAssertEqual(run(["Welcome back, how did it go? Again."], said: said).1, .speech, "longer than the said line")
        XCTAssertEqual(run(["Welcome back"], said: said).1, .speech, "only the start of it: not equal")
        XCTAssertEqual(run(["Welcome home"], said: said).0, .speech, "decided as soon as it differs")
    }

    func testWhileBackingOffAnyWordsAreQuiet() {
        let (during, _, at) = run(["[mood:calm:2]", "Hi", " there"], suppressed: true)
        XCTAssertEqual(during, .quiet(.suppressed)); XCTAssertEqual(at, 1)
    }

    // MARK: Rules

    func testNormalizeIgnoresTagsCaseAndSpacing() {
        XCTAssertEqual(PerceptionLoop.normalize("[mood:happy:2]  Hello,\n  World "), "hello, world")
        XCTAssertTrue(PerceptionLoop.isRepeat("HELLO,   world", saidToday: ["hello, world"]))
        XCTAssertFalse(PerceptionLoop.isRepeat("", saidToday: [""]))
    }

    func testOnlyTodaysSaidLinesCountAsRepeats() {
        let tz = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000 + 12 * 3600)
        let acts = [act(.said("old line"), .ignored, at: now.addingTimeInterval(-3 * 86400)), act(.said("Today line"), .pending, at: now.addingTimeInterval(-3600)),
                    act(.face("curious"), .pending, at: now.addingTimeInterval(-60)), act(.looked, .pending, at: now.addingTimeInterval(-30))]
        XCTAssertEqual(PerceptionLoop.saidToday(acts, now: now, timeZone: tz), ["today line"])
    }

    func testTheCompanionBacksOffAfterTwoIgnoredLinesUntilTheUserOrANewOverheardLineArrives() {
        let ign = { (s: String, m: Double) in self.act(.said(s), .ignored, at: self.t0.addingTimeInterval(m * 60)) }
        XCTAssertFalse(PerceptionLoop.suppressed(acts: [ign("a", 1)], releasedAt: nil), "one ignored line")
        XCTAssertFalse(PerceptionLoop.suppressed(acts: [ign("a", 1), act(.said("b"), .answered, at: t0.addingTimeInterval(120))], releasedAt: nil))
        XCTAssertFalse(PerceptionLoop.suppressed(acts: [ign("a", 1), act(.said("b"), .pending, at: t0.addingTimeInterval(120))], releasedAt: nil))
        XCTAssertTrue(PerceptionLoop.suppressed(acts: [ign("a", 1), ign("b", 2)], releasedAt: nil))
        XCTAssertTrue(PerceptionLoop.suppressed(acts: [ign("a", 1), ign("b", 2)], releasedAt: t0.addingTimeInterval(60)), "released before the last line: still backing off")
        XCTAssertFalse(PerceptionLoop.suppressed(acts: [ign("a", 1), ign("b", 2)], releasedAt: t0.addingTimeInterval(180)))
        XCTAssertTrue(PerceptionLoop.suppressed(acts: [ign("a", 1), act(.face("x"), .ignored, at: t0.addingTimeInterval(90)), ign("b", 2)], releasedAt: nil), "faces and looks are not lines")
    }

    func testTheStopPhrasesAsTheWholeUtteranceOrItsFirstWords() {
        for s in ["Stop", "stop.", "Be quiet!", "quiet", "Shut up", "not now", "Not now, please", "leave me alone", "Stop talking", "stop, I'm busy"] {
            XCTAssertTrue(PerceptionLoop.toldToStop(s), s)
        }
        for s in ["what time is it", "please stop", "stopwatch", "I can't stop laughing", "quietly now", ""] {
            XCTAssertFalse(PerceptionLoop.toldToStop(s), s)
        }
        XCTAssertEqual(PerceptionLoop.outcome(forUtterance: "shut up"), .toldToStop)
        XCTAssertEqual(PerceptionLoop.outcome(forUtterance: "yes it went well"), .answered)
    }

    // MARK: Outcomes through the job

    private func job(_ s: PerceptionStore, ready: Bool = true) -> PerceptionJob {
        let j = PerceptionJob(store: s)
        j.modeOn = { true }; j.remoteValid = { true }
        j.ready = { ready }
        j.clock = { self.t0.addingTimeInterval(1000) }
        j.start = { _ in true }
        return j
    }

    func testAnAddressedTurnSettlesPendingActsAnsweredOrToldToStopAndTheNextReportSettlesTheRestIgnored() async {
        let s = store()
        let a1 = s.acted(.said("one"), at: t0), a2 = s.acted(.face("curious"), at: t0.addingTimeInterval(5))
        let j = job(s)
        j.userAddressed("yes, hello")
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.answered, .answered])
        _ = (a1, a2)
        let a3 = s.acted(.said("two"), at: t0.addingTimeInterval(500))
        j.userAddressed("Not now")
        XCTAssertEqual(s.snapshot.acts.first { $0.id == a3.id }?.outcome, .toldToStop)
        XCTAssertEqual(s.snapshot.acts.prefix(2).map(\.outcome), [.answered, .answered], "settled acts are not settled twice")
        // No addressed turn after this one: the next report settles it ignored.
        s.acted(.said("three"), at: t0.addingTimeInterval(600))
        let report = await job(s).send()
        XCTAssertNotNil(report)
        XCTAssertEqual(s.snapshot.acts.last?.outcome, .ignored)
        XCTAssertEqual(report?.acts.last?.outcome, .ignored, "the report shows what came of the last act")
        XCTAssertEqual(s.snapshot.acts.prefix(3).map(\.outcome), [.answered, .answered, .toldToStop])
    }

    func testATickWithNothingNewSettlesNothingAgainAndReportBuiltMovesTheLastReport() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        let j = job(s)
        let sent1 = await j.send(); XCTAssertNotNil(sent1)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.ignored])
        XCTAssertEqual(s.snapshot.lastReport, t0.addingTimeInterval(1000))
        let sent2 = await j.send(); XCTAssertNotNil(sent2)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.ignored], "unchanged")
        XCTAssertEqual(j.reports, 2)
    }

    func testNothingIsSentWhenATurnCannotStartAndTheEventFlagClearsOnASentReport() async {
        let s = store()
        let blocked = job(s, ready: false)
        let none = await blocked.send(); XCTAssertNil(none); XCTAssertNil(s.snapshot.lastReport)
        let j = job(s)
        j.eventArrived()
        XCTAssertTrue(j.eventPending)
        let sent3 = await j.send(); XCTAssertNotNil(sent3)
        XCTAssertFalse(j.eventPending)
        let due = await j.hasWork()
        XCTAssertFalse(due, "a report was just built: not due for the interval")
    }

    func testANewOverheardLineEndsTheBackOffAndSuppressedIsReadFromTheStoreActs() {
        let s = store()
        s.acted(.said("a"), at: t0); s.acted(.said("b"), at: t0.addingTimeInterval(60))
        s.settlePendingActs(.ignored)
        let j = job(s)
        XCTAssertTrue(j.suppressed)
        s.overheard("did you hear that", speaker: "Lance", at: t0.addingTimeInterval(120))
        j.eventArrived()
        XCTAssertFalse(j.suppressed)
    }

    // MARK: The held stream

    private struct Boom: Error {}
    private func source(_ events: [LLMEvent], throwing: Bool = false) -> AsyncThrowingStream<LLMEvent, Error> {
        AsyncThrowingStream { c in for e in events { c.yield(e) }; if throwing { c.finish(throwing: Boom()) } else { c.finish() } }
    }
    private func turn(said: [String] = [], suppressed: Bool = false) -> ProactiveTurn {
        ProactiveTurn(reportID: UUID(), reportText: "Situation: x", saidToday: said.map(PerceptionLoop.normalize), suppressed: suppressed)
    }
    private func drain(_ t: ProactiveTurn, _ events: [LLMEvent], throwing: Bool = false) async -> [LLMEvent] {
        var out: [LLMEvent] = []
        do { for try await e in t.gated(source(events, throwing: throwing)) { out.append(e) } } catch {}
        return out
    }

    func testSpeechFlowsOnWithTheHeldTokensFirstAndQuietSpeaksNothing() async {
        let t = turn()
        let out = await drain(t, [.reasoning, .token("[mood:"), .token("calm:2] Hi"), .token(" there")])
        XCTAssertEqual(out, [.reasoning, .token("[mood:"), .token("calm:2] Hi"), .token(" there")])
        XCTAssertTrue(t.released); XCTAssertNil(t.quiet)
        let q = turn()
        let none = await drain(q, [.token("[qu"), .token("iet]"), .token(" trailing")])
        XCTAssertEqual(none, []); XCTAssertEqual(q.quiet, .quiet)
    }

    func testARepeatedOrBackedOffAnswerIsDroppedAndAToolCallWithNoWordsBeforeItGoesThrough() async {
        let r = turn(said: ["Welcome back"])
        let dropped = await drain(r, [.token("welcome"), .token(" back")])
        XCTAssertEqual(dropped, []); XCTAssertEqual(r.quiet, .repeated)
        let s = turn(suppressed: true)
        let dropped2 = await drain(s, [.token("Hello")])
        XCTAssertEqual(dropped2, []); XCTAssertEqual(s.quiet, .suppressed)
        let calls = [ToolCall(id: "1", name: "look")]
        let c = turn()
        let out = await drain(c, [.toolCalls(calls)])
        XCTAssertEqual(out, [.toolCalls(calls)]); XCTAssertNil(c.quiet, "a call alone is not a quiet answer")
        let words = turn()
        let out2 = await drain(words, [.token("Let me look"), .toolCalls(calls)])
        XCTAssertEqual(out2, [.token("Let me look"), .toolCalls(calls)], "the words before the calls come first")
    }

    func testAFailedStreamWithNothingInItIsAFailureNotASilentAnswer() async {
        let t = turn()
        _ = await drain(t, [], throwing: true)
        XCTAssertEqual(t.quiet, .failed)
    }

    // MARK: The decision step (spec K)

    func testTheDecisionRequestSamplesAtTheLowestTemperatureAndOtherwiseAsTheVoiceDoes() {
        let p = PerceptionDecision.sampling(maxTokens: 9)
        XCTAssertEqual(p.temperature, SamplingParams.ranges["temperature"]?.min)
        XCTAssertEqual(p.maxTokens, 9)
        var expected = SamplingParams.voiceDefault
        expected.temperature = p.temperature; expected.maxTokens = 9
        XCTAssertEqual(p, expected)
    }

    func testTheTokenBoundIsTheTokensOfQuietPlusTheLongestTag() {
        XCTAssertEqual(PerceptionDecision.maxTokens(quiet: 3, tag: 9), 12)
        XCTAssertEqual(PerceptionDecision.maxTokens(quiet: 7, tag: 5), 12)
        XCTAssertEqual(PerceptionDecision.longestTag.count, Mood.allCases.map { "[mood:\($0.rawValue):3]".count }.max())
    }

    func testADecidedReportIsAskedAgainOnQuietThenAtTheLowestTemperatureAndNeverDropped() {
        typealias D = PerceptionDecision
        XCTAssertEqual(D.next(after: .first, quiet: .quiet, decidedSpeak: true), .retry)
        XCTAssertEqual(D.next(after: .retry, quiet: .quiet, decidedSpeak: true), .lowTemp)
        XCTAssertNil(D.next(after: .lowTemp, quiet: .quiet, decidedSpeak: true), "the low-temperature line was the last try")
        XCTAssertNil(D.next(after: .first, quiet: .quiet, decidedSpeak: false), "the decision was not speak: the answer stands")
        XCTAssertNil(D.next(after: .first, quiet: .quiet, decidedSpeak: true, suppressed: true), "backing off: the words are silenced whatever the model says")
        for r in [ProactiveGate.Reason.repeated, .suppressed, .empty, .failed] {
            XCTAssertNil(D.next(after: .first, quiet: r, decidedSpeak: true), "\(r): a rule of the loop, not the model's `[quiet]`")
        }
    }

    func testOnlyQuietIsQuietAndEverythingElseGoesOnToTheTurn() {
        XCTAssertEqual(PerceptionDecision.read("[quiet]"), .quiet)
        XCTAssertEqual(PerceptionDecision.read(" [quiet]\n"), .quiet)
        XCTAssertEqual(PerceptionDecision.read("[mood:calm:2] [quiet]"), .quiet, "a tag in front is looked through")
        XCTAssertEqual(PerceptionDecision.read("[mood:curious:3] Hey there"), .speak)
        XCTAssertEqual(PerceptionDecision.read("[mood:curious:3]"), .speak, "a tag alone is a face change")
        XCTAssertEqual(PerceptionDecision.read("Hello"), .speak)
        XCTAssertEqual(PerceptionDecision.read("[qui"), .speak, "cut off before it was clear")
        XCTAssertEqual(PerceptionDecision.read(""), .speak, "no answer: the turn decides")
    }

    private func decided(_ answer: PerceptionDecision.Answer?) -> PerceptionDecision.Result? {
        answer.map { PerceptionDecision.Result(answer: $0, text: $0 == .quiet ? "[quiet]" : "Hi", ms: 12, maxTokens: 9) }
    }

    func testAQuietDecisionBuildsTheReportAndStartsNoTurn() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        let j = job(s)
        var started = 0
        j.start = { _ in started += 1; return true }
        j.decide = { _ in self.decided(.quiet) }
        let report = await j.send()
        XCTAssertNotNil(report)
        XCTAssertEqual(started, 0, "no second step")
        XCTAssertEqual(s.snapshot.lastReport, t0.addingTimeInterval(1000))
        XCTAssertEqual(j.reports, 1)
        XCTAssertEqual(j.lastDecision?.answer, .quiet)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.ignored])
    }

    func testASpeakDecisionAFailedOneAndNoDecisionAllStartTheTurn() async {
        for answer in [PerceptionDecision.Answer.speak, nil] {
            let s = store()
            let j = job(s)
            var started = 0
            j.start = { _ in started += 1; return true }
            j.decide = { _ in self.decided(answer) }
            let report = await j.send()
            XCTAssertNotNil(report)
            XCTAssertEqual(started, 1)
            XCTAssertEqual(j.lastDecision?.answer, answer)
            XCTAssertEqual(j.reports, 1)
        }
    }

    func testAUserTurnThatBeginsDuringTheDecisionAbandonsItAndLeavesTheActsPending() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        var ready = true
        let j = job(s)
        j.ready = { ready }
        var started = 0
        j.start = { _ in started += 1; return true }
        j.decide = { _ in
            XCTAssertTrue(j.deciding)
            ready = false   // a user turn begins
            j.abandonDecision()
            return self.decided(.speak)
        }
        let report = await j.send()
        XCTAssertNil(report)
        XCTAssertEqual(started, 0)
        XCTAssertNil(s.snapshot.lastReport, "the report was not built")
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.pending])
        XCTAssertFalse(j.deciding)
        XCTAssertNil(j.lastDecision)
    }

    func testTheSchedulerIsNotDueWhileADecisionIsInFlight() async {
        let s = store()
        let j = job(s)
        let gate = expectation(description: "decision running")
        let release = expectation(description: "release")
        j.decide = { _ in gate.fulfill(); await self.fulfillment(of: [release]); return self.decided(.quiet) }
        let sending = Task { @MainActor in await j.send() }
        await fulfillment(of: [gate])
        let due = await j.hasWork()
        XCTAssertFalse(due)
        release.fulfill()
        _ = await sending.value
    }

    func testACancelledDecisionIsAbandonedEvenWhenTheGuardHoldsAgain() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        let j = job(s)
        var started = 0
        j.start = { _ in started += 1; return true }
        j.decide = { _ in j.abandonDecision(); return nil }
        let report = await j.send()
        XCTAssertNil(report); XCTAssertEqual(started, 0)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.pending])
    }

    func testAUserTurnThatAddressesTheCompanionDuringTheDecisionSettlesTheActsAsItWould() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        var ready = true
        let j = job(s)
        j.ready = { ready }
        j.decide = { _ in
            ready = false
            j.userAddressed("yes, hello")   // settles what is pending: nothing is, the report settled it
            j.abandonDecision()
            return self.decided(.speak)
        }
        let report = await j.send()
        XCTAssertNil(report)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.answered])
    }

    func testAnAddressedTurnThatDidNotCancelTheDecisionStillAbandonsTheReportAndTheFirstOneSettlesTheActs() async {
        let s = store()
        s.acted(.said("x"), at: t0)
        let j = job(s)
        var started = 0
        j.start = { _ in started += 1; return true }
        j.decide = { _ in
            j.userAddressed("stop")        // the first addressed turn
            j.userAddressed("hello again")
            return self.decided(.speak)
        }
        let report = await j.send()
        XCTAssertNil(report); XCTAssertEqual(started, 0)
        XCTAssertNil(s.snapshot.lastReport)
        XCTAssertEqual(s.snapshot.acts.map(\.outcome), [.toldToStop])
    }
}
