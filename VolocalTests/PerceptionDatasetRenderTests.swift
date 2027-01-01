import XCTest
@testable import Volocal

// target: sim (pure rendering: scene specs in, the app's own report, memory block and reflection input text out)
/// The renderer behind `scripts/perception-dataset/`: the training examples' reports, memory blocks and reflection inputs are written by the
/// app's own `SituationReport`, `MemoryBlock` and `ReflectionPrompt`, never by a copy of their format. Specs are JSON; times are local
/// `yyyy-MM-dd HH:mm` strings in the spec's time zone.
final class PerceptionDatasetRenderTests: XCTestCase {
    struct Spec: Decodable {
        struct Over: Decodable { var t: String; var speaker: String; var text: String }
        struct Glance: Decodable { var t: String; var text: String }
        struct Sense: Decodable { var name: String; var text: String }
        struct Agenda: Decodable { var what: String; var when: String }
        struct Act: Decodable { var t: String; var kind: String; var text: String?; var outcome: String }
        struct Report: Decodable {
            var id: String; var tz: String; var now: String; var lastExchange: String?
            var overheard: [Over] = []; var glance: Glance?; var senses: [Sense] = []; var agenda: [Agenda] = []; var acts: [Act] = []
        }
        struct Entry: Decodable { var from: String; var to: String; var text: String }
        struct Memory: Decodable {
            var entries: [Entry] = []; var facts: [String] = []
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: Keys.self)
                entries = try c.decodeIfPresent([Entry].self, forKey: .entries) ?? []
                facts = try c.decodeIfPresent([String].self, forKey: .facts) ?? []
            }
            enum Keys: String, CodingKey { case entries, facts }
        }
        struct Event: Decodable {
            var t: String; var type: String; var text: String?; var speaker: String?; var kind: String?; var outcome: String?
        }
        struct Reflection: Decodable {
            var id: String; var tz: String; var now: String; var memory: Memory?; var agenda: [Agenda] = []; var events: [Event] = []
        }
        struct Mem: Decodable { var id: String; var tz: String; var memory: Memory }
        var reports: [Report] = []
        var reflections: [Reflection] = []
        var memories: [Mem] = []
    }

    private func date(_ s: String, _ tz: TimeZone) throws -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = tz; f.dateFormat = "yyyy-MM-dd HH:mm"; f.isLenient = true   // a local time inside a daylight-saving gap moves to the hour after
        return try XCTUnwrap(f.date(from: s), "bad time \(s)")
    }
    private func zone(_ id: String) throws -> TimeZone { try XCTUnwrap(TimeZone(identifier: id), "bad zone \(id)") }

    private func kind(_ k: String, _ text: String?) throws -> SituationReport.Act.Kind {
        switch k {
        case "said": return .said(try XCTUnwrap(text))
        case "face": return .face(try XCTUnwrap(text))
        case "looked": return .looked
        case "noted": return .noted(try XCTUnwrap(text))
        default: throw XCTSkip("unknown act kind \(k)")
        }
    }
    private func outcome(_ s: String) throws -> SituationReport.Act.Outcome { try XCTUnwrap(SituationReport.Act.Outcome(rawValue: s), "bad outcome \(s)") }

    private func report(_ r: Spec.Report) throws -> String {
        let tz = try zone(r.tz)
        var rep = SituationReport(now: try date(r.now, tz), lastExchange: try r.lastExchange.map { try date($0, tz) }, timeZone: tz)
        rep.overheard = try r.overheard.map { .init(time: try date($0.t, tz), speaker: $0.speaker, text: $0.text) }
        rep.glance = try r.glance.map { .init(time: try date($0.t, tz), text: $0.text) }
        rep.senses = r.senses.map { .init(name: $0.name, text: $0.text) }
        rep.agenda = r.agenda.map { .init(what: $0.what, when: $0.when) }
        rep.acts = try r.acts.map { .init(time: try date($0.t, tz), kind: try kind($0.kind, $0.text), outcome: try outcome($0.outcome)) }
        return rep.text
    }

    private func memory(_ m: Spec.Memory, _ tz: TimeZone) throws -> String {
        var seq: Int64 = 0
        let entries = try m.entries.map { e -> MemoryEntry in
            seq += 1
            return MemoryEntry(id: UUID(), level: .note, startTs: try date(e.from + " 12:00", tz), endTs: try date(e.to + " 12:00", tz), firstSeq: seq, lastSeq: seq, text: e.text)
        }
        let facts = m.facts.map { f -> MemoryFact in seq += 1; return MemoryFact(id: UUID(), text: f, sourceSeq: seq, ts: Date()) }
        return MemoryBlock.render(entries: entries, facts: facts, timeZone: tz)
    }

    private func reflection(_ r: Spec.Reflection) throws -> String {
        let tz = try zone(r.tz)
        let events = try r.events.map { e -> ReflectionPrompt.Event in
            let t = try date(e.t, tz)
            switch e.type {
            case "user": return .user(t, try XCTUnwrap(e.text))
            case "assistant": return .assistant(t, try XCTUnwrap(e.text))
            case "overheard": return .overheard(t, speaker: try XCTUnwrap(e.speaker), try XCTUnwrap(e.text))
            case "act": return .act(t, try kind(try XCTUnwrap(e.kind), e.text), try outcome(try XCTUnwrap(e.outcome)))
            default: throw XCTSkip("unknown event type \(e.type)")
            }
        }
        return ReflectionPrompt.userMessage(now: try date(r.now, tz), memory: try r.memory.map { try memory($0, tz) } ?? "",
                                            agenda: r.agenda.map { .init(what: $0.what, when: $0.when) }, events: events, timeZone: tz)
    }

    private func render(_ spec: Spec) throws -> [String: Any] {
        [
            "reports": try spec.reports.map { ["id": $0.id, "report": try report($0)] },
            "reflections": try spec.reflections.map { ["id": $0.id, "input": try reflection($0)] },
            "memories": try spec.memories.map { ["id": $0.id, "memory": try memory($0.memory, try zone($0.tz))] },
        ]
    }

    /// The spec decoder maps every field to the app's own types: the posted sample report and reflection input come out byte for byte.
    func testSpecsRenderThePostedSamples() throws {
        func resource(_ name: String) throws -> String {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: (name as NSString).deletingPathExtension, withExtension: "txt"))
            return try String(contentsOf: url, encoding: .utf8)
        }
        let json = """
        {"reports": [{"id": "s", "tz": "America/Chicago", "now": "2026-12-31 19:05", "lastExchange": "2026-12-31 16:55",
          "overheard": [{"t": "2026-12-31 18:58", "speaker": "Lance", "text": "I'll call her after dinner."},
                        {"t": "2026-12-31 19:01", "speaker": "someone else", "text": "Did you see where I put the charger?"},
                        {"t": "2026-12-31 19:01", "speaker": "Lance", "text": "By the couch, I think."}],
          "glance": {"t": "2026-12-31 18:59", "text": "Lance at the kitchen table with a laptop open; a second person is standing by the counter; the room is lit."},
          "senses": [{"name": "location", "text": "home since 5:30 pm"}, {"name": "calendar", "text": "nothing else today; tomorrow 9:00 am Dentist"},
                     {"name": "motion", "text": "still, 6,200 steps today"}, {"name": "phone", "text": "screen off, charging, battery 80 %"},
                     {"name": "network", "text": "home Wi-Fi, Mac reachable"}, {"name": "audio", "text": "phone speaker"},
                     {"name": "sound", "text": "dishes, two voices"}, {"name": "weather", "text": "2 °C, clear, dark since 4:48 pm"},
                     {"name": "health", "text": "slept 6 h 10 min last night"}, {"name": "focus", "text": "off"}, {"name": "playing", "text": "nothing"}],
          "agenda": [{"what": "ask how the presentation went", "when": "Lance is back home and not talking to someone"},
                     {"what": "remind Lance to book the dentist", "when": "Friday 2027-01-01 around 9:00 am"}],
          "acts": [{"t": "2026-12-31 17:32", "kind": "said", "text": "Welcome back. How did the presentation go?", "outcome": "ignored"},
                   {"t": "2026-12-31 18:40", "kind": "face", "text": "curious", "outcome": "ignored"},
                   {"t": "2026-12-31 18:59", "kind": "looked", "outcome": "pending"}]}],
         "memories": [{"id": "m", "tz": "America/Chicago", "memory": {"entries": [
            {"from": "2027-01-15", "to": "2027-01-15", "text": "The user, Dana, has a dog Biscuit who turns 7 on June 3."},
            {"from": "2027-01-16", "to": "2027-01-17", "text": "They talked about a trip to Lisbon."}],
            "facts": ["I'm Dana", "my dog Biscuit turns 7 on June 3"]}}],
         "reflections": [{"id": "f", "tz": "America/Chicago", "now": "2026-12-31 22:30",
          "memory": {"facts": ["my name is Lance", "my cat is called Miso"]},
          "agenda": [{"what": "ask how the presentation went", "when": "Lance is back home and not talking to someone"}],
          "events": [{"t": "2026-12-31 07:50", "type": "user", "text": "I've got the big presentation at two today and I'm nervous."},
                     {"t": "2026-12-31 07:50", "type": "assistant", "text": "You've prepared for it. Want to run the opening past me?"},
                     {"t": "2026-12-31 17:32", "type": "act", "kind": "said", "text": "Welcome back. How did the presentation go?", "outcome": "ignored"},
                     {"t": "2026-12-31 18:40", "type": "overheard", "speaker": "Lance", "text": "Yeah mom, Sunday lunch works, I'll be there around one."},
                     {"t": "2026-12-31 20:10", "type": "user", "text": "The presentation went well. My boss wants a follow-up deck by Friday though."},
                     {"t": "2026-12-31 20:10", "type": "assistant", "text": "That's great news. Friday is tight, when do you want to start on it?"},
                     {"t": "2026-12-31 21:15", "type": "user", "text": "Remind me tomorrow morning to book the dentist, around nine."},
                     {"t": "2026-12-31 21:15", "type": "assistant", "text": "I will, tomorrow around nine."}]}]}
        """
        let out = try render(try JSONDecoder().decode(Spec.self, from: Data(json.utf8)))
        let reports = try XCTUnwrap(out["reports"] as? [[String: String]])
        XCTAssertEqual(reports[0]["report"], try resource("situation-report.txt").trimmingCharacters(in: .newlines))
        let refl = try XCTUnwrap(out["reflections"] as? [[String: String]])
        XCTAssertEqual(refl[0]["input"], try resource("reflection-input.txt").trimmingCharacters(in: .newlines))
        let mem = try XCTUnwrap(out["memories"] as? [[String: String]])
        XCTAssertTrue(try XCTUnwrap(mem[0]["memory"]).hasPrefix("Earlier:\n[2027-01-15] The user, Dana"))
        XCTAssertTrue(try XCTUnwrap(mem[0]["memory"]).hasSuffix("Known facts:\n- I'm Dana\n- my dog Biscuit turns 7 on June 3"))
    }

    /// Renders the specs named by `VOLOCAL_DATASET_SPECS` to `VOLOCAL_DATASET_OUT` (`scripts/perception-dataset/generate.py render`).
    func testRenderTheDatasetSpecs() throws {
        let env = ProcessInfo.processInfo.environment
        guard let specs = env["VOLOCAL_DATASET_SPECS"], let out = env["VOLOCAL_DATASET_OUT"] else { return }   // not a dataset run: the check above is the whole test (a skipped test reads as a crash to scripts/test-changed.sh)
        let spec = try JSONDecoder().decode(Spec.self, from: try Data(contentsOf: URL(fileURLWithPath: specs)))
        let data = try JSONSerialization.data(withJSONObject: try render(spec), options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: out))
    }
}
