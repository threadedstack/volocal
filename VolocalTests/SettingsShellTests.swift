import XCTest
@testable import Volocal

// target: sim (pure UI-state logic: no model, audio, thermal, lock or performance dependency)
@MainActor
final class SettingsShellTests: XCTestCase {
    func testTabsAreTheSettingsTabsInOrder() {
        XCTAssertEqual(SettingsTab.allCases.map(\.rawValue), ["brain", "persona", "rules", "remote", "voice", "face", "camera", "memory", "knowledge"])
        XCTAssertEqual(SettingsTab(word: "Remote"), .remote)
        XCTAssertNil(SettingsTab(word: "nope"))
    }

    func testOpenSelectsTabAndCloseDismisses() {
        let s = SettingsSheetState.shared
        s.close()
        s.open(.voice)
        XCTAssertTrue(s.isPresented)
        XCTAssertEqual(s.tab, .voice)
        s.open()   // no tab: keeps the last one
        XCTAssertEqual(s.tab, .voice)
        s.close()
        XCTAssertFalse(s.isPresented)
    }

    func testClosingTheDrawerLeavesThePersonaEditor() {
        PersonaSheetState.shared.editing = UUID()
        SettingsSheetState.shared.open(.persona)
        SettingsSheetState.shared.close()
        XCTAssertNil(PersonaSheetState.shared.editing, "reopening the Persona tab starts at the list")
    }

    func testDrawerSettingsControlOpensTheShell() throws {
        let s = SettingsSheetState.shared
        s.close()
        s.tab = .face
        XCTAssertFalse(s.isPresented)
        s.open()
        XCTAssertTrue(s.isPresented, "the drawer's Settings button calls SettingsSheetState.open()")
        s.close()
    }
}
