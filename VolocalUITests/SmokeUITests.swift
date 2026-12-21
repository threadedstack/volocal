import XCTest

/// Real-touch smoke (S01): open the drawer, open Settings, switch tabs, close. Best-effort on a physical
/// device (needs Settings > Developer > Enable UI Automation); runs in the Simulator regardless.
final class SmokeUITests: XCTestCase {
    func testDrawerOpensSettingsAndTabsSwitch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-VolocalUIFace"]
        app.launch()
        // The face (or its loading screen) is the root; wait for the face tap target.
        let face = app.otherElements["face.toggleDrawer"]
        XCTAssertTrue(face.waitForExistence(timeout: 30), "face never appeared")
        face.tap()
        let settings = app.buttons["drawer.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "drawer did not open")
        settings.tap()
        XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 10), "settings did not open\n\(app.debugDescription)")
        for tab in ["remote", "voice", "face", "brain"] {
            let b = app.buttons["settings.tab.\(tab)"]
            XCTAssertTrue(b.waitForExistence(timeout: 5), "tab \(tab) missing")
            b.tap()
            XCTAssertTrue(app.descendants(matching: .any)["settings.content.\(tab)"].waitForExistence(timeout: 5), "tab \(tab) did not show")
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "settings-\(tab)"; shot.lifetime = .keepAlways; add(shot)
        }
        app.buttons["settings.tab.persona"].tap()
        XCTAssertTrue(app.buttons["persona.new"].waitForExistence(timeout: 5), "persona list not hosted in the Persona tab")
        let p = XCTAttachment(screenshot: app.screenshot()); p.name = "settings-persona"; p.lifetime = .keepAlways; add(p)
        app.buttons["settings.done"].tap()
        XCTAssertTrue(app.buttons["settings.done"].waitForNonExistence(timeout: 5), "settings did not close")
    }
}
