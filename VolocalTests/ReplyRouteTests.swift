// target: sim
import XCTest
@testable import Volocal

/// A reply records the route of the backend that answers it, never the route of an earlier reply (a local reply after a remote one is `local`).
@MainActor
final class ReplyRouteTests: XCTestCase {
    func testBackendsThatDecideTheRouteNameIt() {
        XCTAssertEqual(LLMManager.route(ofBackend: "local"), "local")
        XCTAssertEqual(LLMManager.route(ofBackend: "remote"), "remote")
    }
    func testTheRouterDecidesPerReply() {
        XCTAssertNil(LLMManager.route(ofBackend: "router"))
    }
}
