import XCTest
@testable import Volocal

// target: sim
final class FrameWindowTests: XCTestCase {
    private func img(_ t: TimeInterval) -> VisionImage {
        VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: t)
    }
    private func window(_ times: [TimeInterval], now: TimeInterval) -> FrameWindow {
        var w = FrameWindow()
        for t in times { w.add(img(t), now: now) }
        return w
    }

    func testZeroFrames() {
        XCTAssertTrue(FrameWindow().select(since: 0, now: 100, tokensPerFrame: 66).isEmpty)
    }

    func testOneFrameIsTheNewest() {
        let w = window([99], now: 100)
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 66).count, 1)
    }

    func testManyFramesUnderBudgetAllKeptInOrder() {
        let w = window([97, 98, 99], now: 100)
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 66).map(\.capturedAt), [97, 98, 99])
    }

    func testWindowDropsFramesOlderThanTenSeconds() {
        let w = window([80, 89, 91, 99], now: 100)
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 66).map(\.capturedAt), [91, 99])
    }

    func testSelectionStartsAtThePreviousReplyEnd() {
        let w = window([91, 93, 95, 97, 99], now: 100)
        XCTAssertEqual(w.select(since: 96, now: 100, tokensPerFrame: 66).map(\.capturedAt), [97, 99])
        XCTAssertTrue(w.select(since: 99.5, now: 100, tokensPerFrame: 66).isEmpty)
    }

    func testBudgetCapEvenlySpacedWithNewestIncluded() {
        // 1024 / 400 = 2 frames out of 10: the oldest and the newest.
        let times = (0..<10).map { 90.5 + Double($0) * 0.9 }
        let w = window(times, now: 100)
        let out = w.select(since: 0, now: 100, tokensPerFrame: 400)
        XCTAssertEqual(out.map(\.capturedAt), [times[0], times[9]])
    }

    func testBudgetOverTokensPerFrameFramesEvenlySpacedNewestIncluded() {
        let times = (0..<20).map { 90.2 + Double($0) * 0.45 }
        let w = window(times, now: 100)
        let out = w.select(since: 0, now: 100, tokensPerFrame: 66)   // 1024 / 66 = 15 of the 20 frames
        XCTAssertEqual(FrameWindow.imageBudget, 1024)
        XCTAssertEqual(FrameWindow.maxFramesPerTurn, 16)
        XCTAssertEqual(out.count, 15)
        XCTAssertEqual(out.first?.capturedAt, times[0])
        XCTAssertEqual(out.last?.capturedAt, times[19])
        let idx = (0..<15).map { Int((Double($0) * 19.0 / 14.0).rounded()) }
        XCTAssertEqual(out.map(\.capturedAt), idx.map { times[$0] }, "evenly spaced over the window")
    }

    func testAtMostSixteenFramesAt64Tokens() {
        let times = (0..<40).map { 90.2 + Double($0) * 0.2 }
        let w = window(times, now: 100)
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 64).count, 16)
    }

    func testBudgetOfOneKeepsOnlyTheNewest() {
        let w = window([95, 97, 99], now: 100)
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 1024).map(\.capturedAt), [99])
        XCTAssertEqual(w.select(since: 0, now: 100, tokensPerFrame: 5000).map(\.capturedAt), [99])
    }

    func testMemoryIsBounded() {
        var w = FrameWindow()
        for i in 0..<500 { w.add(img(99 + Double(i) * 0.0001), now: 100) }
        XCTAssertEqual(w.count, FrameWindow.maxFrames)
    }

    func testEncodedStateAndPercentile() {
        var w = window([99], now: 100)
        let id = w.images[0].id
        XCTAssertFalse(w.isEncoded(id))
        w.markEncoded(id)
        XCTAssertTrue(w.isEncoded(id))
        XCTAssertEqual(FrameStats.percentile([10, 20, 30, 40], 0.5), 20)
        XCTAssertEqual(FrameStats.percentile([10, 20, 30, 40], 0.95), 40)
    }
}
