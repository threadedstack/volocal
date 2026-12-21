import XCTest
@testable import Volocal

/// S06: what the Face tab's settings do to the live face. Deterministic: injected clock + seeded RNG.
// target: sim (pure logic: no model, audio, thermal, lock or performance dependency)
@MainActor
final class FaceSettingsTests: XCTestCase {
    private final class Time { var t = 1000.0 }

    private func make(followSettings: Bool = false) -> (FaceController, Time) {
        let time = Time()
        var clock = FaceClock()
        clock.wall = { time.t }
        return (FaceController(clock: clock, seed: 7, followSettings: followSettings), time)
    }

    private func run(_ c: FaceController, _ time: Time, _ seconds: Double) {
        for _ in 0..<Int(seconds * 60) { time.t += 1.0 / 60; _ = c.tick(now: time.t) }
    }

    func testIdleMotionOffHoldsDriftAndSaccadesAtZero() {
        let (c, time) = make()
        run(c, time, 6)
        XCTAssertNotEqual(c.drift.x, 0, "micro-motion on: the gaze drifts")
        c.idleMotion = false
        run(c, time, 0.1)
        XCTAssertEqual(c.drift.x, 0); XCTAssertEqual(c.drift.y, 0)
        var maxSac: Float = 0
        for _ in 0..<(60 * 6) {
            time.t += 1.0 / 60; _ = c.tick(now: time.t)
            maxSac = max(maxSac, abs(c.saccade.x), abs(c.saccade.y))
        }
        XCTAssertEqual(maxSac, 0, "no saccade offset while micro-motion is off")
    }

    func testFaceFollowsSettingsIncludingSleepScale() {
        let shared = SettingsStore.shared
        let saved = (shared.face, shared.debug)
        defer { shared.face = saved.0; shared.debug = saved.1 }
        let (c, time) = make(followSettings: true)
        shared.debug.sleepScale = 1
        shared.face.sleepAfterSec = 120
        shared.face.accentHex = "#FF4488"
        shared.face.idleMotion = false
        XCTAssertEqual(c.sleepAfter, 120)
        XCTAssertFalse(c.idleMotion)
        XCTAssertEqual(c.accent.r, 1, accuracy: 0.01)
        XCTAssertEqual(c.accent.g, Float(0x44) / 255, accuracy: 0.01)
        shared.debug.sleepScale = 24
        XCTAssertEqual(c.sleepAfter, 5, "debug.sleepScale divides the sleep delay")
        c.pipelineState(.idle)
        run(c, time, 4)
        XCTAssertNotEqual(c.phase, .sleepy)
        run(c, time, 2)
        XCTAssertEqual(c.phase, .sleepy)
        shared.face.sleepAfterSec = 0
        XCTAssertEqual(c.sleepAfter, 0, "Off means never")
        XCTAssertNotEqual(c.phase, .sleepy, "switching to Off wakes a face that already fell asleep")
        run(c, time, 30)
        XCTAssertNotEqual(c.phase, .sleepy)
    }

    func testPresetsAreValidUniqueAndStartWithTheDefault() {
        let hexes = AccentPreset.all.map(\.hex)
        XCTAssertEqual(Set(hexes).count, hexes.count)
        XCTAssertEqual(Set(AccentPreset.all.map(\.id)).count, hexes.count)
        XCTAssertTrue(hexes.allSatisfy(SettingsStore.isValidHex))
        XCTAssertEqual(hexes.first, FaceSettings().accentHex)
        XCTAssertTrue(SleepChoice.options.contains { $0.seconds == FaceSettings().sleepAfterSec }, "the default delay is a choice")
        XCTAssertTrue(SleepChoice.options.contains { $0.seconds == 0 }, "Off is a choice")
    }
}
