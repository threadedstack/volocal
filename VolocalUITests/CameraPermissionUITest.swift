import XCTest

/// V03: the camera permission alert. The app asks for camera access at launch (`-VolocalRequestCamera`, DEBUG only) and
/// the test taps Allow through `addUIInterruptionMonitor`; afterwards Settings > Camera shows "Allowed". Run once per
/// install through `scripts/uitest.sh -only-testing:VolocalUITests/CameraPermissionUITest` (iOS keeps the answer).
final class CameraPermissionUITest: XCTestCase {
    func testAllowCameraAccess() throws {
        var tapped = false
        let monitor = addUIInterruptionMonitor(withDescription: "Camera permission") { alert in
            for label in ["Allow", "OK"] where alert.buttons[label].exists {
                alert.buttons[label].tap()
                tapped = true
                return true
            }
            return false
        }
        defer { removeUIInterruptionMonitor(monitor) }

        let app = XCUIApplication()
        app.launchArguments = ["-VolocalUIFace", "-VolocalRequestCamera"]
        app.launch()
        let face = app.otherElements["face.toggleDrawer"]
        XCTAssertTrue(face.waitForExistence(timeout: 30), "face never appeared")
        // The monitor only runs when the test interacts with the app: tap the face until the alert has been answered.
        for _ in 0..<10 where !tapped {
            face.tap()
            if app.buttons["drawer.settings"].waitForExistence(timeout: 2) { break }
        }
        if !app.buttons["drawer.settings"].exists { face.tap() }
        XCTAssertTrue(app.buttons["drawer.settings"].waitForExistence(timeout: 10), "drawer did not open")
        app.buttons["drawer.settings"].tap()
        XCTAssertTrue(app.buttons["settings.tab.camera"].waitForExistence(timeout: 10), "settings did not open")
        app.buttons["settings.tab.camera"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.content.camera"].waitForExistence(timeout: 5), "Camera tab did not show")
        let permission = app.staticTexts["camera.permission"]
        XCTAssertTrue(permission.waitForExistence(timeout: 5))
        XCTAssertEqual(permission.label, "Allowed", "camera permission after the alert (tapped=\(tapped))")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "camera-settings"; shot.lifetime = .keepAlways; add(shot)
    }
}
