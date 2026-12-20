import XCTest

/// Best-effort probe (H01): XCUITest on a physical device needs Settings > Developer >
/// Enable UI Automation. The result is recorded as evidence; it is not a gate.
final class UIAutomationProbeTests: XCTestCase {
    func testAppLaunches() {
        let app = XCUIApplication()
        app.launchArguments = ["-VolocalTestHost"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    }

    /// Gaps row #4: physically locks the phone with the lock button and holds it locked for 150 s,
    /// while scripts/device.sh's lock preflight is run from the Mac against the real locked phone.
    func testZPhysicalLockHold() {
        let app = XCUIApplication()
        app.launchArguments = ["-VolocalTestHost"]
        app.launch()
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        print("VOLOCAL_PHONE_LOCKED_AT \(Date().timeIntervalSince1970)")
        Thread.sleep(forTimeInterval: 150)
    }
}
