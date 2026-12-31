import XCTest
@testable import Volocal

// target: sim (pure decisions: no model, audio, thermal, lock or performance dependency)
/// Perception mode loads no local chat model: the load decision and what a change of mode does to the resident model.
final class LocalModelPolicyTests: XCTestCase {
    func testOnlyPerceptionSkipsTheLoad() {
        XCTAssertFalse(LocalModelPolicy.shouldLoad(mode: .perception))
        for m in [LLMMode.localOnly, .remotePreferredWithLocalFallback, .remoteOnly] { XCTAssertTrue(LocalModelPolicy.shouldLoad(mode: m), "\(m)") }
    }

    func testIntoPerceptionUnloadsWhateverIsHeld() {
        XCTAssertEqual(LocalModelPolicy.onModeChange(from: .localOnly, to: .perception, holdsModel: true, wanted: true), .unload)
        XCTAssertEqual(LocalModelPolicy.onModeChange(from: .localOnly, to: .perception, holdsModel: true, wanted: false), .unload)
        XCTAssertEqual(LocalModelPolicy.onModeChange(from: .localOnly, to: .perception, holdsModel: false, wanted: true), .none)
    }

    func testOutOfPerceptionLoadsTheSelectedModelOnlyWhenNoneIsHeld() {
        for m in [LLMMode.localOnly, .remotePreferredWithLocalFallback, .remoteOnly] {
            XCTAssertEqual(LocalModelPolicy.onModeChange(from: .perception, to: m, holdsModel: false, wanted: true), .load, "\(m)")
            XCTAssertEqual(LocalModelPolicy.onModeChange(from: .perception, to: m, holdsModel: true, wanted: true), .none, "\(m)")
            XCTAssertEqual(LocalModelPolicy.onModeChange(from: .perception, to: m, holdsModel: false, wanted: false), .none, "\(m)")
            XCTAssertEqual(LocalModelPolicy.onModeChange(from: .localOnly, to: m, holdsModel: false, wanted: true), .none, "a change between local modes loads nothing")
        }
    }
}
