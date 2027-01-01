import SoundAnalysis
import XCTest
@testable import Volocal

// target: sim (wording from numbers, the addressed rule, the sound mapping, the place model: no model, audio hardware, thermal or lock dependency)
/// The senses of perception mode (spec section K): the words each sense writes, the rule that tells a turn from an overheard line, the sound
/// scene and the places learned from where the phone is.
@MainActor
final class PerceptionSensesTests: XCTestCase {
    private let tz = TimeZone(identifier: "America/Chicago")!
    private func at(_ h: Int, _ m: Int, day: Int = 31, month: Int = 12, year: Int = 2026) -> Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = tz
        return c.date(from: DateComponents(year: year, month: month, day: day, hour: h, minute: m))!
    }

    // MARK: Wording

    func testLocationWording() {
        let now = at(19, 0)
        XCTAssertEqual(SenseWording.location(.home, since: at(17, 30), now: now, tz: tz), "home since 5:30 pm")
        XCTAssertEqual(SenseWording.location(.work, since: at(9, 2), now: now, tz: tz), "work since 9:02 am")
        XCTAssertEqual(SenseWording.location(.other(town: "Portland"), since: at(14, 10), now: now, tz: tz), "out in Portland since 2:10 pm")
        XCTAssertEqual(SenseWording.location(.other(town: nil), since: at(23, 40, day: 30), now: now, tz: tz), "out since yesterday 11:40 pm")
    }

    func testCalendarWording() {
        let now = at(15, 0)
        let dentist = SenseWording.CalendarItem(title: "Dentist", start: at(9, 0, day: 5, month: 1, year: 2027), end: at(10, 0, day: 5, month: 1, year: 2027))
        let morning = SenseWording.CalendarItem(title: "Standup", start: at(9, 0), end: at(9, 30))
        XCTAssertEqual(SenseWording.calendar(now: now, events: [morning, dentist], tz: tz), "nothing else today; Tuesday 9:00 am Dentist")
        XCTAssertEqual(SenseWording.calendar(now: now, events: [], tz: tz), "nothing today")
        let tomorrow = SenseWording.CalendarItem(title: "Dentist", start: at(9, 0, day: 1, month: 1, year: 2027), end: at(10, 0, day: 1, month: 1, year: 2027))
        XCTAssertEqual(SenseWording.calendar(now: at(23, 0), events: [tomorrow], tz: tz), "nothing today; tomorrow 9:00 am Dentist")
        let busy = SenseWording.CalendarItem(title: "Review", start: at(14, 30), end: at(15, 30))
        let later = SenseWording.CalendarItem(title: "Gym", start: at(17, 0), end: at(18, 0))
        XCTAssertEqual(SenseWording.calendar(now: now, events: [busy, later], tz: tz), "now Review until 3:30 pm; next 5:00 pm Gym")
        let reminder = SenseWording.CalendarItem(title: "Call mom", start: at(17, 0), end: at(17, 0))
        XCTAssertEqual(SenseWording.calendar(now: now, events: [], reminders: [reminder], tz: tz), "nothing today; reminders: Call mom 5:00 pm")
    }

    func testMotionPhoneNetworkAudioWording() {
        XCTAssertEqual(SenseWording.motion(.still, steps: 6_243), "still, 6,200 steps today")
        XCTAssertEqual(SenseWording.motion(.walking, steps: nil), "walking")
        XCTAssertEqual(SenseWording.motion(nil, steps: 800), "800 steps today")
        XCTAssertEqual(SenseWording.phone(screenOn: false, charging: true, battery: 79), "screen off, charging, battery 80 %")
        XCTAssertEqual(SenseWording.phone(screenOn: true, charging: false, battery: 42, hot: true), "screen on, on battery, battery 40 %, hot")
        XCTAssertEqual(SenseWording.network(.wifi(name: "Casa", home: true), macReachable: true), "home Wi-Fi, Mac reachable")
        XCTAssertEqual(SenseWording.network(.wifi(name: "Cafe", home: false), macReachable: false), "Wi-Fi Cafe, Mac not reachable")
        XCTAssertEqual(SenseWording.network(.offline, macReachable: false), "offline")
        XCTAssertEqual(SenseWording.audioRoute(port: "Speaker", name: "Speaker"), "phone speaker")
        XCTAssertEqual(SenseWording.audioRoute(port: "BluetoothA2DPOutput", name: "AirPods"), "Bluetooth AirPods")
    }

    func testWeatherHealthFocusPlayingPhotosWording() {
        XCTAssertEqual(SenseWording.weather(tempC: 2.2, fahrenheit: false, condition: "Clear", sunrise: at(7, 41), sunset: at(16, 48), now: at(18, 0), tz: tz),
                       "2 °C, clear, dark since 4:48 pm")
        XCTAssertEqual(SenseWording.weather(tempC: 18, fahrenheit: true, condition: "Partly Cloudy", sunrise: at(7, 41), sunset: at(16, 48), now: at(12, 0), tz: tz),
                       "64 °F, partly cloudy, light until 4:48 pm")
        XCTAssertEqual(SenseWording.weather(tempC: 0, fahrenheit: false, condition: "Snow", sunrise: at(7, 41), sunset: at(16, 48), now: at(5, 0), tz: tz),
                       "0 °C, snow, dark until 7:41 am")
        XCTAssertEqual(SenseWording.health(sleepMinutes: 370, heartRate: nil, workout: nil), "slept 6 h 10 min last night")
        XCTAssertEqual(SenseWording.health(sleepMinutes: nil, heartRate: 72, workout: "Running 30 min"), "heart 72 bpm, workout today Running 30 min")
        XCTAssertEqual(SenseWording.health(sleepMinutes: nil, heartRate: nil, workout: nil), "nothing")
        XCTAssertEqual(SenseWording.focus(on: false), "off")
        XCTAssertEqual(SenseWording.playing(title: nil, artist: nil, paused: false), "nothing")
        XCTAssertEqual(SenseWording.playing(title: "Song", artist: "Band", paused: true), "paused \"Song\" by Band")
        XCTAssertEqual(SenseWording.photos(lastTaken: at(18, 58), now: at(19, 0), tz: tz), "a photo was just taken")
        XCTAssertEqual(SenseWording.photos(lastTaken: at(18, 0), now: at(19, 0), tz: tz), "last photo taken at 6:00 pm")
        XCTAssertEqual(SenseWording.photos(lastTaken: at(18, 0, day: 30), now: at(19, 0), tz: tz), "no new photos", "a photo from another day is not new")
        XCTAssertEqual(SenseWording.photos(lastTaken: nil, now: at(19, 0), tz: tz), "no new photos")
    }

    func testSpeakerLabel() {
        XCTAssertEqual(SenseWording.speaker(userName: nil), "the user")
        XCTAssertEqual(SenseWording.speaker(userName: "  "), "the user")
        XCTAssertEqual(SenseWording.speaker(userName: "Lance"), "Lance")
        XCTAssertEqual(SenseWording.speaker(userName: "Lance", scene: "dishes, voices"), "Lance", "one voice is the user")
        XCTAssertEqual(SenseWording.speaker(userName: "Lance", scene: "dishes, several voices"), "someone else")
        XCTAssertEqual(SenseWording.speaker(userName: "Lance", scene: "TV"), "TV")
    }

    func testUserNameFromFacts() {
        XCTAssertEqual(SenseWording.userName(fromFacts: ["likes tea", "My name is lance"]), "Lance")
        XCTAssertEqual(SenseWording.userName(fromFacts: ["The user's name is Sara Jones"]), "Sara")
        XCTAssertEqual(SenseWording.userName(fromFacts: ["call me Bo"]), "Bo")
        XCTAssertNil(SenseWording.userName(fromFacts: ["has a dog called Rex", "likes tea"]))
    }

    // MARK: Addressed or overheard

    private func store() -> PerceptionStore {
        PerceptionStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString)/perception.json"))
    }

    func testAFinalIsAddressedOnlyWhileTheCompanionSpokeSinceTheLastReport() {
        let s = store()
        XCTAssertFalse(s.isAddressed, "the companion has not spoken")
        s.spoke(at: at(18, 0))
        XCTAssertTrue(s.isAddressed, "it spoke and no report was built since")
        s.reportBuilt(at: at(18, 5), timeZone: tz)
        XCTAssertFalse(s.isAddressed, "a report was built after it spoke")
        s.spoke(at: at(18, 6))
        XCTAssertTrue(s.isAddressed, "it spoke again after the report")
    }

    func testEveryOverheardLineAndChangedReadingPokesTheLoop() {
        let s = store()
        var pokes = 0
        s.onEvent = { pokes += 1 }
        s.overheard("hello there", speaker: "the user")
        XCTAssertEqual(pokes, 1)
        s.observe("phone", "screen off, charging, battery 80 %")
        XCTAssertEqual(pokes, 2)
        s.observe("phone", "screen off, charging, battery 80 %")
        XCTAssertEqual(pokes, 2, "an unchanged reading is not an event")
        s.observe("phone", "screen on, charging, battery 80 %")
        XCTAssertEqual(pokes, 3)
    }

    func testLastSpokeSurvivesARelaunchAndResetsWithThePhone() {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString)/perception.json")
        let a = PerceptionStore(fileURL: u)
        a.spoke(at: at(18, 0))
        XCTAssertEqual(PerceptionStore(fileURL: u).snapshot.lastSpoke, at(18, 0))
        a.reset()
        XCTAssertNil(a.snapshot.lastSpoke)
    }

    // MARK: Sound scene

    func testSoundSceneNamesWhatIsSure() {
        XCTAssertEqual(SoundScene.text([("dishes_pots_pans", 0.9), ("speech", 0.7), ("dog", 0.2)]), "dishes, voices")
        XCTAssertEqual(SoundScene.text([("door_bell", 0.8)]), "doorbell")
        XCTAssertEqual(SoundScene.text([("dog_bark", 0.9), ("dog_growl", 0.8), ("knock", 0.6)]), "dog, knock")
        XCTAssertEqual(SoundScene.text([("silence", 0.95), ("wind_noise_microphone", 0.4)]), "silence")
        XCTAssertEqual(SoundScene.text([("wind_noise_microphone", 0.9)]), "nothing notable", "a sound that is not reported names nothing")
        XCTAssertEqual(SoundScene.text([("speech", 0.3)]), "nothing notable", "not sure enough")
    }

    func testSoundSceneWordsAreRealClassifierLabels() throws {
        let known = Set(try SNClassifySoundRequest(classifierIdentifier: .version1).knownClassifications)
        for label in SoundScene.words.keys { XCTAssertTrue(known.contains(label), "\(label) is not a label of the built-in classifier") }
        XCTAssertTrue(known.contains(SoundScene.silence))
    }

    func testASceneIsWrittenOnceItHeldForTwoWindows() {
        var s = SoundSceneSmoother()
        XCTAssertNil(s.feed("music"))
        XCTAssertEqual(s.feed("music"), "music")
        XCTAssertNil(s.feed("music"), "unchanged")
        XCTAssertNil(s.feed("dishes"))
        XCTAssertNil(s.feed(nil))
        XCTAssertNil(s.feed("dishes"), "the run was broken")
        XCTAssertEqual(s.feed("dishes"), "dishes")
    }

    // MARK: Places

    func testHomeIsWhereThePhoneSpendsTheNightAndWorkWhereItSpendsWeekdays() {
        var m = PlaceModel()
        let home = (lat: 45.5231, lon: -122.6765), office = (lat: 45.5400, lon: -122.6600), cafe = (lat: 45.5300, lon: -122.6500)
        XCTAssertEqual(m.kind(lat: home.lat, lon: home.lon, tz: tz), .other, "nothing learned yet")
        for d in 1...3 { m.add(lat: home.lat, lon: home.lon, at: at(2, 30, day: d), tz: tz) }
        for d in [28, 29, 30] { m.add(lat: office.lat, lon: office.lon, at: at(11, 0, day: d), tz: tz) }   // Monday..Wednesday of that week
        m.add(lat: cafe.lat, lon: cafe.lon, at: at(20, 0), tz: tz)   // an evening fix is not kept
        XCTAssertEqual(m.samples.count, 6)
        XCTAssertEqual(m.kind(lat: home.lat + 0.0003, lon: home.lon, tz: tz), .home)
        XCTAssertEqual(m.kind(lat: office.lat, lon: office.lon, tz: tz), .work)
        XCTAssertEqual(m.kind(lat: cafe.lat, lon: cafe.lon, tz: tz), .other)
    }
}
