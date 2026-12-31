import XCTest
@testable import Volocal

// target: sim (pure wording, rendering and parsing: no model, audio, thermal, lock or performance dependency)
/// Perception mode's wording: the paragraph after the mood instruction, the situation report, the reflection prompt and its answer.
/// The text the model reads is pinned by resource files (any change is a deliberate one, seen in the diff).
final class PerceptionPromptTests: XCTestCase {
    private func resource(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension), "\(name) is missing from the test bundle")
        return try String(contentsOf: url, encoding: .utf8)
    }
    private let tz = TimeZone(identifier: "America/Chicago")!
    /// 2026-12-31 (a Thursday) at `h:m` in the fixed zone, `dayOffset` days later.
    private func at(_ h: Int, _ m: Int, day: Int = 31, month: Int = 12, year: Int = 2026) -> Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = tz
        return c.date(from: DateComponents(year: year, month: month, day: day, hour: h, minute: m))!
    }

    // MARK: The mode

    @MainActor func testPerceptionIsARemoteOnlyMode() {
        XCTAssertTrue(LLMMode.perception.isRemoteOnly)
        XCTAssertTrue(LLMMode.remoteOnly.isRemoteOnly)
        XCTAssertFalse(LLMMode.localOnly.isRemoteOnly)
        XCTAssertFalse(LLMMode.remotePreferredWithLocalFallback.isRemoteOnly)
        XCTAssertEqual(BrainSettingsModel.modeID(.perception), "perception")
        XCTAssertEqual(LLMMode(rawValue: "perception"), .perception, "the setting round-trips")
    }

    // MARK: The system prompt

    func testThePerceptionParagraphFollowsTheMoodInstructionInsideTheProtectedSuffix() throws {
        var c = PromptComposer.compose()
        XCTAssertEqual(c.suffix, PromptComposer.separator + MoodPrompt.instruction(), "the other modes' suffix is unchanged")
        c.perception = true
        XCTAssertEqual(c.suffix, PromptComposer.separator + MoodPrompt.instruction() + PromptComposer.separator + PerceptionPrompt.instruction)
        XCTAssertEqual(PerceptionPrompt.instruction, try resource("perception-instruction.txt"))
        XCTAssertTrue(c.full.hasSuffix(c.suffix), "the suffix is the end of the system prompt")
        XCTAssertTrue(c.full.hasPrefix(c.persona))
    }

    func testTheToolLeadStillRewritesTheMoodInstructionWithThePerceptionParagraphPresent() {
        var c = PromptComposer.compose(); c.perception = true
        let look = ToolSpec(name: "look", description: "d", schema: .none)
        let s = PromptComposer.suffix(c.suffix, tools: [look])
        XCTAssertTrue(s.contains("call the look tool first, with no mood tag. Otherwise begin every reply with"))
        XCTAssertTrue(s.hasSuffix(PromptComposer.separator + PerceptionPrompt.instruction))
        XCTAssertFalse(s.contains("Begin every reply with"))
    }

    func testAPastedCopyOfThePerceptionParagraphIsStrippedFromAPersona() {
        let c = PromptComposer.compose(persona: "Be kind.\n\n" + PerceptionPrompt.instruction + "\n\nAlways.")
        XCTAssertEqual(c.persona, "Be kind.\n\n\n\nAlways.")
    }

    // MARK: The situation report

    private func fullReport() -> SituationReport {
        SituationReport(
            now: at(19, 5), lastExchange: at(16, 55),
            overheard: [.init(time: at(18, 58), speaker: "Lance", text: "I'll call her after dinner."),
                        .init(time: at(19, 1), speaker: "someone else", text: "Did you see where I put the charger?"),
                        .init(time: at(19, 1), speaker: "Lance", text: "By the couch, I think.")],
            glance: .init(time: at(18, 59), text: "Lance at the kitchen table with a laptop open; a second person is standing by the counter; the room is lit."),
            senses: [.init(name: "location", text: "home since 5:30 pm"),
                     .init(name: "calendar", text: "nothing else today; tomorrow 9:00 am Dentist"),
                     .init(name: "motion", text: "still, 6,200 steps today"),
                     .init(name: "phone", text: "screen off, charging, battery 80 %"),
                     .init(name: "network", text: "home Wi-Fi, Mac reachable"),
                     .init(name: "audio", text: "phone speaker"),
                     .init(name: "sound", text: "dishes, two voices"),
                     .init(name: "weather", text: "2 °C, clear, dark since 4:48 pm"),
                     .init(name: "health", text: "slept 6 h 10 min last night"),
                     .init(name: "focus", text: "off"),
                     .init(name: "playing", text: "nothing")],
            agenda: [.init(what: "ask how the presentation went", when: "Lance is back home and not talking to someone"),
                     .init(what: "remind Lance to book the dentist", when: "Friday 2027-01-01 around 9:00 am")],
            acts: [.init(time: at(17, 32), kind: .said("Welcome back. How did the presentation go?"), outcome: .ignored),
                   .init(time: at(18, 40), kind: .face("curious"), outcome: .ignored),
                   .init(time: at(18, 59), kind: .looked, outcome: .pending)],
            timeZone: tz)
    }

    func testTheFullReportIsPinned() throws {
        XCTAssertEqual(fullReport().text, try resource("situation-report.txt"))
    }

    func testTheQuietReportHasEverySectionWithNone() throws {
        let r = SituationReport(now: at(2, 10, day: 1, month: 1, year: 2027), lastExchange: at(23, 30), senses: [.init(name: "location", text: "home since 5:30 pm"), .init(name: "phone", text: "screen off, charging, battery 100 %"), .init(name: "sound", text: "silence")], timeZone: tz)
        XCTAssertEqual(r.text, try resource("situation-report-quiet.txt"))
        let bare = SituationReport(now: at(2, 10, day: 1, month: 1, year: 2027), timeZone: tz)
        XCTAssertEqual(bare.text, """
        Situation: Friday 2027-01-01 2:10 am. No exchange yet.
        Overheard since the last report:
        none
        Last glance: none
        Senses:
        none
        Agenda:
        none
        My recent acts:
        none
        """)
    }

    func testEveryOutcomeWordAndActKind() {
        let acts: [SituationReport.Act] = [
            .init(time: at(9, 0), kind: .said("Morning."), outcome: .answered),
            .init(time: at(9, 5), kind: .face("curious"), outcome: .ignored),
            .init(time: at(9, 10), kind: .looked, outcome: .pending),
            .init(time: at(9, 15), kind: .noted("Lance left for work at 9:10 am."), outcome: .pending),
            .init(time: at(9, 20), kind: .said("Did you take the charger?"), outcome: .toldToStop)]
        let r = SituationReport(now: at(9, 30), acts: acts, timeZone: tz)
        XCTAssertEqual(r.text.components(separatedBy: "My recent acts:\n")[1], """
        - [9:00 am] said: Morning. -> answered
        - [9:05 am] face: curious -> ignored
        - [9:10 am] looked -> pending
        - [9:15 am] noted: Lance left for work at 9:10 am. -> pending
        - [9:20 am] said: Did you take the charger? -> told to stop
        """)
        XCTAssertEqual(SituationReport.Act.Outcome.allWords, ["answered", "ignored", "told to stop", "pending"])
    }

    func testAStampFromAnotherDayNamesTheDay() {
        let now = at(0, 20, day: 1, month: 1, year: 2027)
        XCTAssertEqual(SituationReport.stamp(at(0, 5, day: 1, month: 1, year: 2027), now: now, tz), "12:05 am")
        XCTAssertEqual(SituationReport.stamp(at(23, 40), now: now, tz), "yesterday 11:40 pm")
        XCTAssertEqual(SituationReport.stamp(at(23, 40, day: 29), now: now, tz), "2026-12-29 11:40 pm")
        let r = SituationReport(now: now, overheard: [.init(time: at(23, 59), speaker: "Lance", text: "night")], glance: .init(time: at(23, 40, day: 29), text: "dark"),
                                acts: [.init(time: at(23, 50), kind: .said("Sleep well."), outcome: .answered)], timeZone: tz)
        XCTAssertTrue(r.text.contains("[yesterday 11:59 pm] Lance: night"))
        XCTAssertTrue(r.text.contains("Last glance (2026-12-29 11:40 pm): dark"))
        XCTAssertTrue(r.text.contains("- [yesterday 11:50 pm] said: Sleep well. -> answered"))
    }

    func testTimeWording() {
        XCTAssertEqual(SituationReport.elapsed(40), "40 s")
        XCTAssertEqual(SituationReport.elapsed(12 * 60), "12 min")
        XCTAssertEqual(SituationReport.elapsed(2 * 3600 + 10 * 60 + 5), "2 h 10 min")
        XCTAssertEqual(SituationReport.elapsed(2 * 86400 + 3 * 3600), "2 d 3 h")
        XCTAssertEqual(SituationReport.elapsed(3600), "1 h")
        XCTAssertEqual(SituationReport.clock(at(0, 5), tz), "12:05 am")
        XCTAssertEqual(SituationReport.clock(at(12, 0), tz), "12:00 pm")
        XCTAssertEqual(SituationReport.dateTime(at(19, 5), tz), "Thursday 2026-12-31 7:05 pm")
        XCTAssertEqual(SituationReport.oneLine(" two\nlines  here "), "two lines here")
    }

    // MARK: Reflection

    private func reflectionInput() -> String {
        ReflectionPrompt.userMessage(
            now: at(22, 30),
            memory: MemoryBlock.render(entries: [], facts: [MemoryFact(id: UUID(), text: "my name is Lance", sourceSeq: 1, ts: at(8, 0)), MemoryFact(id: UUID(), text: "my cat is called Miso", sourceSeq: 2, ts: at(8, 0))], timeZone: tz),
            agenda: [.init(what: "ask how the presentation went", when: "Lance is back home and not talking to someone")],
            events: [.user(at(7, 50), "I've got the big presentation at two today and I'm nervous."),
                     .assistant(at(7, 50), "You've prepared for it. Want to run the opening past me?"),
                     .overheard(at(18, 40), speaker: "Lance", "Yeah mom, Sunday lunch works, I'll be there around one."),
                     .act(at(17, 32), .said("Welcome back. How did the presentation go?"), .ignored),
                     .user(at(20, 10), "The presentation went well. My boss wants a follow-up deck by Friday though."),
                     .assistant(at(20, 10), "That's great news. Friday is tight, when do you want to start on it?"),
                     .user(at(21, 15), "Remind me tomorrow morning to book the dentist, around nine."),
                     .assistant(at(21, 15), "I will, tomorrow around nine.")],
            timeZone: tz)
    }

    func testTheReflectionPromptIsPinned() throws {
        XCTAssertEqual(ReflectionPrompt.systemPrompt, try resource("reflection-prompt.txt"))
        XCTAssertEqual(reflectionInput(), try resource("reflection-input.txt"))
        let lines = reflectionInput().components(separatedBy: "Since the last planning step:\n")[1].components(separatedBy: "\n")
        XCTAssertTrue(lines.contains { $0.hasPrefix("[2026-12-31 5:32 pm] I said:") } && lines[2].hasPrefix("[2026-12-31 5:32 pm]"), "events are printed in time order whatever order they were given: \(lines)")
    }

    func testAnEmptyReflectionInputSaysNone() {
        XCTAssertEqual(ReflectionPrompt.userMessage(now: at(22, 30), memory: "", agenda: [], events: [], timeZone: tz), """
        Now: Thursday 2026-12-31 10:30 pm.
        Current agenda:
        none
        Since the last planning step:
        none
        """)
    }

    func testTheReflectionAnswerIsParsed() throws {
        let text = """
        {"intentions": [{"what": "remind Lance to book the dentist", "when": "Friday 2027-01-01 9:00 am", "why": "he asked for it"}], "facts": ["my boss wants a follow-up deck by Friday"], "questions_i_am_curious_about": ["how the deck is going"]}
        """
        let out = try XCTUnwrap(ReflectionPrompt.parse(text))
        XCTAssertEqual(out.intentions, [.init(what: "remind Lance to book the dentist", when: "Friday 2027-01-01 9:00 am", why: "he asked for it")])
        XCTAssertEqual(out.facts, ["my boss wants a follow-up deck by Friday"])
        XCTAssertEqual(out.questions, ["how the deck is going"])
        XCTAssertEqual(ReflectionPrompt.parse("Sure! " + text + " Done."), out, "prose around the object is ignored")
        XCTAssertEqual(ReflectionPrompt.parse(#"{"intentions": [], "facts": [], "questions_i_am_curious_about": []}"#), ReflectionPrompt.Output())
        XCTAssertNil(ReflectionPrompt.parse("no json here"))
        XCTAssertNil(ReflectionPrompt.parse("{broken"))
        XCTAssertNil(ReflectionPrompt.parse(#"{"foo": 1}"#), "an object without the intentions list is not the form")
        XCTAssertEqual(ReflectionPrompt.parse(#"{"intentions": [], "facts": ["a", 1, "b"]}"#)?.facts, ["a", "b"], "a non-string entry is dropped, not the list")
        XCTAssertEqual(ReflectionPrompt.parse(#"{"intentions": [{"what": "x"}]}"#)?.intentions, [], "an intention without its condition is dropped")
    }
}
