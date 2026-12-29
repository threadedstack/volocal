// target: sim
import XCTest
@testable import Volocal

/// A read that failed on a dead backend goes again exactly once.
final class RecoveredReadTests: XCTestCase {
    func testRetriesOnceAfterRecovery() async throws {
        var reads = 0, recoveries = 0
        let out = try await RecoveredRead.run(read: { () async throws -> Int in
            reads += 1
            if reads == 1 { throw LlamaContextError.decodeFailed }
            return reads
        }, failedBackend: { true }, recover: { recoveries += 1; return true })
        XCTAssertEqual(out, 2)
        XCTAssertEqual(recoveries, 1)
    }

    func testSecondFailureIsThrownNotRetried() async {
        var reads = 0, recoveries = 0
        do {
            _ = try await RecoveredRead.run(read: { () async throws -> Int in reads += 1; throw LlamaContextError.decodeFailed },
                                            failedBackend: { true }, recover: { recoveries += 1; return true })
            XCTFail("must throw")
        } catch { XCTAssertEqual(reads, 2); XCTAssertEqual(recoveries, 1) }
    }

    func testFailureOnAHealthyBackendOrWithoutRecoveryIsNotRetried() async {
        var reads = 0
        do {
            _ = try await RecoveredRead.run(read: { () async throws -> Int in reads += 1; throw LlamaContextError.decodeFailed }, failedBackend: { false }, recover: { true })
            XCTFail("must throw")
        } catch { XCTAssertEqual(reads, 1) }
        reads = 0
        do {
            _ = try await RecoveredRead.run(read: { () async throws -> Int in reads += 1; throw LlamaContextError.decodeFailed }, failedBackend: { true }, recover: { false })
            XCTFail("must throw")
        } catch { XCTAssertEqual(reads, 1) }
    }
}
