import XCTest
@testable import Volocal

// target: sim (a JSON store and the report it builds: no model, audio, thermal, lock or performance dependency)
/// The perception store (spec section K): what the senses write, what the report and the reflection read, what a relaunch keeps.
@MainActor
final class PerceptionStoreTests: XCTestCase {
    private var dirs: [URL] = []
    override func tearDown() { for d in dirs { try? FileManager.default.removeItem(at: d) } }
    private func url() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("perception-\(UUID().uuidString)")
        dirs.append(d); return d.appendingPathComponent("perception.json")
    }
    private let tz = TimeZone(identifier: "America/Chicago")!
    private func at(_ h: Int, _ m: Int, day: Int = 31) -> Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = tz
        return c.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m))!
    }

    func testAnUnchangedReadingKeepsItsTimeAndAChangedOneTakesTheNew() {
        let s = PerceptionStore(fileURL: url())
        s.observe("location", "home since 5:30 pm", at: at(17, 30))
        s.observe("location", "home since 5:30 pm", at: at(18, 0))
        XCTAssertEqual(s.snapshot.readings["location"], .init(text: "home since 5:30 pm", at: at(17, 30)))
        s.observe("location", "away since 6:10 pm", at: at(18, 10))
        XCTAssertEqual(s.snapshot.readings["location"]?.at, at(18, 10))
        s.clear(sense: "location")
        XCTAssertNil(s.snapshot.readings["location"])
    }

    func testTheReportShowsTheSensesInTheSpecOrderThenUnknownOnesByName() {
        let s = PerceptionStore(fileURL: url())
        for (n, t) in [("zeta", "z"), ("weather", "2 °C"), ("location", "home"), ("alpha", "a"), ("calendar", "nothing today")] { s.observe(n, t, at: at(9, 0)) }
        XCTAssertEqual(s.report(now: at(9, 5), lastExchange: nil, timeZone: tz).senses.map(\.name), ["location", "calendar", "weather", "alpha", "zeta"])
    }

    func testTheReportCarriesOnlyWhatWasOverheardSinceTheLastReportAndTheDaysActs() {
        let s = PerceptionStore(fileURL: url())
        s.overheard("old line", speaker: "Lance", at: at(8, 0))
        s.reportBuilt(at: at(8, 30), timeZone: tz)
        s.overheard("new line", speaker: "Lance", at: at(8, 45))
        s.acted(.said("yesterday's line"), at: at(20, 0, day: 30))
        let a = s.acted(.face("curious"), at: at(8, 50))
        let r = s.report(now: at(9, 0), lastExchange: at(7, 0), timeZone: tz)
        XCTAssertEqual(r.overheard.map(\.text), ["new line"])
        XCTAssertEqual(r.acts, [.init(time: at(8, 50), kind: .face("curious"), outcome: .pending)])
        XCTAssertEqual(r.sinceLast, "Last exchange 2 h ago.")
        XCTAssertEqual(a.outcome, .pending)
        s.settlePendingActs(.ignored)
        XCTAssertEqual(s.report(now: at(9, 0), lastExchange: nil, timeZone: tz).acts.first?.outcome, .ignored)
        s.settlePendingActs(.answered)
        XCTAssertEqual(s.report(now: at(9, 0), lastExchange: nil, timeZone: tz).acts.first?.outcome, .ignored, "a settled act stays settled")
    }

    func testReflectionReplacesTheAgendaWhole() {
        let s = PerceptionStore(fileURL: url())
        s.reflected(.init(intentions: [.init(what: "a", when: "w1", why: "y")], facts: [], questions: ["q1"]), at: at(22, 0))
        s.reflected(.init(intentions: [.init(what: "b", when: "w2", why: "")], facts: ["f"], questions: []), at: at(23, 0))
        XCTAssertEqual(s.agendaItems, [.init(what: "b", when: "w2")])
        XCTAssertEqual(s.snapshot.agenda, [.init(what: "b", when: "w2", why: "")])
        XCTAssertEqual(s.snapshot.lastReflection, at(23, 0))
    }

    func testReflectionEventsComeFromTheActsAndTheOverheardLogSinceThePoint() {
        let s = PerceptionStore(fileURL: url())
        s.overheard("early", speaker: "TV", at: at(7, 0))
        s.overheard("late", speaker: "Lance", at: at(9, 0))
        s.acted(.looked, at: at(8, 0)); s.acted(.noted("n"), at: at(10, 0))
        XCTAssertEqual(s.overheardEvents(since: at(8, 0)), [.overheard(at(9, 0), speaker: "Lance", "late")])
        XCTAssertEqual(s.actEvents(since: at(8, 0)), [.act(at(10, 0), .noted("n"), .pending)])
    }

    func testARelaunchKeepsEverythingAndResetEmptiesIt() {
        let u = url()
        let s = PerceptionStore(fileURL: u)
        s.observe("phone", "charging", at: at(9, 0)); s.glanced("a lit room", at: at(9, 1)); s.overheard("hi", speaker: "Lance", at: at(9, 2))
        s.acted(.said("hello"), at: at(9, 3)); s.acted(.face("curious"), at: at(9, 4)); s.acted(.looked, at: at(9, 5)); s.acted(.noted("n"), at: at(9, 6))
        s.settlePendingActs(.toldToStop); s.acted(.said("again"), at: at(9, 7)); s.settlePendingActs(.answered); s.acted(.said("once more"), at: at(9, 8)); s.settlePendingActs(.ignored)
        s.acted(.looked, at: at(9, 9))
        s.reflected(.init(intentions: [.init(what: "a", when: "w", why: "y")], facts: [], questions: ["q"]), at: at(9, 10), timeZone: tz)
        let again = PerceptionStore(fileURL: u)
        XCTAssertEqual(again.snapshot, s.snapshot)
        XCTAssertEqual(again.snapshot.acts.map(\.outcome), [.toldToStop, .toldToStop, .toldToStop, .toldToStop, .answered, .ignored, .pending])
        again.reset()
        XCTAssertEqual(again.snapshot, PerceptionStore.Snapshot())
        XCTAssertEqual(PerceptionStore(fileURL: u).snapshot, PerceptionStore.Snapshot(), "the reset is on disk")
    }

    func testPruneDropsOnlyWhatNoReadCanReach() {
        let s = PerceptionStore(fileURL: url())
        s.overheard("a", speaker: "x", at: at(7, 0)); s.overheard("b", speaker: "x", at: at(9, 0))
        s.acted(.looked, at: at(6, 0, day: 30)); s.acted(.looked, at: at(7, 30))
        s.reportBuilt(at: at(8, 0), timeZone: tz)
        XCTAssertEqual(s.snapshot.overheard.map(\.text), ["a", "b"], "the reflection has not read yet: nothing goes")
        XCTAssertEqual(s.snapshot.acts.count, 2, "a report never frees an act: only the reflection reads acts from before the day")
        s.reflected(.init(), at: at(8, 30), timeZone: tz)
        XCTAssertEqual(s.snapshot.overheard.map(\.text), ["b"], "read by both: the line before the earlier point goes")
        XCTAssertEqual(s.snapshot.acts.map(\.time), [at(7, 30)], "yesterday's act goes once the reflection has read it; today's stays for the report")
        let only = PerceptionStore(fileURL: url())
        only.acted(.looked, at: at(6, 0, day: 30)); only.overheard("x", speaker: "x", at: at(6, 0, day: 30))
        only.reflected(.init(), at: at(8, 0), timeZone: tz)
        XCTAssertEqual(only.snapshot.acts.count, 0, "read by the reflection and before the day: gone")
        XCTAssertEqual(only.snapshot.overheard.count, 1, "no report has read the line yet: kept")
    }

    func testAnUnreadableFileStartsEmpty() throws {
        let u = url()
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: u)
        let s = PerceptionStore(fileURL: u)
        XCTAssertEqual(s.snapshot, PerceptionStore.Snapshot())
        s.observe("phone", "charging", at: at(9, 0))
        XCTAssertEqual(PerceptionStore(fileURL: u).snapshot.readings["phone"]?.text, "charging", "and writes over it")
    }
}
