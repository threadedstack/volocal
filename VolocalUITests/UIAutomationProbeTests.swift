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
}
