import XCTest

/// Perception mode's permission prompts (location, motion, calendar, reminders, health, photos, media, focus, camera): the app asks for each
/// (`-VolocalGrantSenses`) and this test taps Allow on every system prompt until the app reports each sense answered. iOS keeps the answers, so
/// a later run finds nothing to tap. Run through `scripts/uitest.sh -only-testing:VolocalUITests/PerceptionPermissionsUITest`.
final class PerceptionPermissionsUITest: XCTestCase {
    /// The buttons that allow, in the order they are preferred (the first prompt of location offers "Allow While Using App").
    private static let allow = ["Allow Full Access", "Allow While Using App", "Allow", "OK", "Turn On All", "Change to Always Allow", "Always Allow"]

    func testAllowEveryPerceptionPermission() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-VolocalUIFace", "-VolocalGrantSenses"]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let probe = app.descendants(matching: .any)["perception.access"]
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "the access probe never appeared")

        func tapAllow(in root: XCUIElement) -> Bool {
            for label in Self.allow where root.buttons[label].exists {
                root.buttons[label].tap()
                return true
            }
            return false
        }
        // Each pass looks for a prompt (system alert, or the Health sheet in the app) and taps it; it ends when no sense is `unknown`.
        for _ in 0..<60 {
            if !probe.label.contains("=unknown") { break }
            let alert = springboard.alerts.firstMatch
            if alert.waitForExistence(timeout: 3) { _ = tapAllow(in: alert); continue }
            if app.alerts.firstMatch.exists { _ = tapAllow(in: app.alerts.firstMatch); continue }
            if tapAllow(in: app) { continue }
            // The Health sheet lists its categories behind a switch and ends with "Allow".
            if app.switches["Turn On All"].exists { app.switches["Turn On All"].tap(); continue }
            app.tap()   // the interruption monitor only runs while the test touches the app
        }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "perception-permissions"; shot.lifetime = .keepAlways; add(shot)
        XCTAssertFalse(probe.label.contains("=unknown"), "senses still waiting on a prompt: \(probe.label)")
        XCTAssertFalse(probe.label.contains("=denied"), "senses denied: \(probe.label)")
    }
}
