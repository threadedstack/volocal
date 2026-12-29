import XCTest
@testable import Volocal

// target: sim (the step arithmetic of context plan 4.4 over given measurements: pure functions, no model, audio or device)
final class CompactionStepTests: XCTestCase {
    private func m(e: Double, v: Double, b: Double) -> StepMeasurements { StepMeasurements(exchange: e, readSpeed: v, breakSeconds: b) }

    func testKIsTheSmallestIntegerThatCatchesUp() {
        // k ≥ (B + k·e) / (v·b): for the plan's example v·b = 3,200, e = 200, B = 6,680: k = 3 (2 needs 2 ≥ 2.21).
        XCTAssertEqual(CompactionStep.k(build: 6680, exchange: 200, readPerBreak: 3200), 3)
        for (B, e, vb) in [(6680, 200.0, 3200.0), (100, 50.0, 400.0), (5000, 300.0, 1000.0), (1, 10.0, 11.0), (12345, 80.0, 2500.0)] {
            let k = CompactionStep.k(build: B, exchange: e, readPerBreak: vb)!
            XCTAssertGreaterThanOrEqual(Double(k) * vb, Double(B) + Double(k) * e, "k=\(k) holds")
            if k > 1 { XCTAssertLessThan(Double(k - 1) * vb, Double(B) + Double(k - 1) * e, "k-1 does not") }
        }
    }

    func testNoSolutionWhenTheBreaksReadLessThanTheConversationAdds() {
        XCTAssertNil(CompactionStep.k(build: 6680, exchange: 200, readPerBreak: 200))   // v·b = e
        XCTAssertNil(CompactionStep.k(build: 6680, exchange: 200, readPerBreak: 150))   // v·b < e
        XCTAssertNil(CompactionStep.k(build: 6680, exchange: 0, readPerBreak: 3200))    // no exchange size
        // The latest the build fits (shared cells), one exchange of room (second context), e (in place, remote).
        let slow = m(e: 200, v: 50, b: 3)
        XCTAssertEqual(CompactionStep.threshold(path: .sharedCells, build: 6680, slow), 6680)
        XCTAssertEqual(CompactionStep.threshold(path: .secondContext, build: 6680, slow), 200)
        XCTAssertEqual(CompactionStep.threshold(path: .inPlace, build: 0, slow), 200)
        XCTAssertEqual(CompactionStep.threshold(path: .remote, build: 0, slow), 200)
    }

    func testThresholdPerMechanism() {
        let x = m(e: 200, v: 400, b: 8)
        XCTAssertEqual(CompactionStep.threshold(path: .sharedCells, build: 6680, x), 6680 + 2 * 3 * 200)   // B + 2·k·e
        XCTAssertEqual(CompactionStep.threshold(path: .secondContext, build: 6680, x), 3 * 200)           // k·e
        XCTAssertEqual(CompactionStep.threshold(path: .inPlace, build: 0, x), 200)
        XCTAssertEqual(CompactionStep.threshold(path: .remote, build: 0, x), 200)
    }

    /// The plan's worked example: Volocal v4 at 36,864, sys 190, R 160, v 400, rul 0, tools 250, T 20, mem 300, e 200, b 8, two uncovered
    /// exchanges, a note of 40 tokens per covered exchange.
    func testWorkedExampleOfTheRebuildPath() {
        let H = 36864 - 190 - 0 - 250 - 300 - 160 - 20
        XCTAssertEqual(H, 35944)
        let fixed = 190 + 0 + 250 + 20 + 300
        let x = m(e: 200, v: 400, b: 8)
        func plan(exchanges n: Int) -> CompactionStep.Plan {
            CompactionStep.plan(path: .sharedCells, free: H - n * 200, fixed: fixed, exchanges: Array(repeating: 200, count: n),
                                notes: Array(repeating: 40, count: 138), x)
        }
        // 140 exchanges (138 covered, 2 uncovered): B = 190 + 250 + 20 + 5,820 + 400 = 6,680, due below 7,880 free; free is 7,944.
        let at140 = plan(exchanges: 140)
        XCTAssertEqual(at140.build, 6680)
        XCTAssertEqual(at140.k, 3)
        XCTAssertEqual(at140.threshold, 7880)
        XCTAssertEqual(at140.leaving, 138)
        XCTAssertFalse(at140.due)
        // One more exchange (h passes 28,064): due. The three uncovered exchanges are the tail, B grows by 200.
        let at141 = plan(exchanges: 141)
        XCTAssertTrue(at141.due)
        XCTAssertEqual(at141.leaving, 138)
        XCTAssertEqual(at141.build, 6880)
    }

    func testTheTailIsNeverLessThanTheNewestExchange() {
        let x = m(e: 100, v: 400, b: 8)
        // Every exchange is covered: the newest stays as the tail.
        let p = CompactionStep.plan(path: .sharedCells, free: 10, fixed: 500, exchanges: [100, 100, 100], notes: [10, 10, 10], x)
        XCTAssertEqual(p.leaving, 2)
        XCTAssertEqual(p.build, 500 + 20 + 100)
        XCTAssertTrue(p.due)
    }

    func testWithNoNotesTheTailIsTheLargestRunThatFits() {
        let x = m(e: 100, v: 400, b: 8)   // v·b = 3,200
        let ex = Array(repeating: 100, count: 40)   // h = 4,000
        // free 5,000: the build that keeps everything (B = 500 + 4,000 = 4,500, k = 2) needs 4,500 + 400 = 4,900: it still fits, not due.
        let fits = CompactionStep.plan(path: .sharedCells, free: 5000, fixed: 500, exchanges: ex, notes: [], x)
        XCTAssertFalse(fits.due)
        XCTAssertEqual(fits.leaving, 0)
        // free 4,000: not any more. The tail is the largest run t with free ≥ B(t) + 2·k(t)·e.
        let cut = CompactionStep.plan(path: .sharedCells, free: 4000, fixed: 500, exchanges: ex, notes: [], x)
        XCTAssertTrue(cut.due)
        XCTAssertGreaterThan(cut.leaving, 0)
        XCTAssertLessThan(Double(4000), CompactionStep.threshold(path: .sharedCells, build: 500 + 4000, x))
        XCTAssertLessThanOrEqual(cut.threshold, 4000, "the tail's build fits")
        let one = CompactionStep.plan(path: .sharedCells, free: 4000, fixed: 500, exchanges: ex, notes: [], x)
        XCTAssertEqual(one.build, 500 + (40 - one.leaving) * 100)
        // One more exchange out would not have been the largest run: the run before it does not fit.
        let longer = 500 + (40 - one.leaving + 1) * 100
        XCTAssertGreaterThan(CompactionStep.threshold(path: .sharedCells, build: longer, x), 4000)
    }

    func testNothingFitsStillKeepsTheNewestExchange() {
        let x = m(e: 100, v: 400, b: 8)
        let p = CompactionStep.plan(path: .sharedCells, free: 50, fixed: 500, exchanges: [100, 100, 100], notes: [], x)
        XCTAssertTrue(p.due)
        XCTAssertEqual(p.leaving, 2)
    }

    func testSecondContextTriggersOnTheLandingExchangesAlone() {
        let x = m(e: 200, v: 400, b: 8)
        let ex = Array(repeating: 200, count: 20)
        // B = 760 + 18 notes of 40 + the 2 uncovered exchanges = 1,880, k = 1: due below k·e = 200 free, and not on B (which a shared build needs).
        let notes = Array(repeating: 40, count: 18)
        let p = CompactionStep.plan(path: .secondContext, free: 250, fixed: 760, exchanges: ex, notes: notes, x)
        XCTAssertEqual(p.build, 1880); XCTAssertEqual(p.k, 1); XCTAssertEqual(p.threshold, 200)
        XCTAssertFalse(p.due)
        XCTAssertTrue(CompactionStep.plan(path: .secondContext, free: 150, fixed: 760, exchanges: ex, notes: notes, x).due)
        XCTAssertTrue(CompactionStep.plan(path: .sharedCells, free: 250, fixed: 760, exchanges: ex, notes: notes, x).due, "a shared build needs B + 2·k·e")
    }

    func testInPlaceMovesTheFewestOldestExchanges() {
        let x = m(e: 200, v: 400, b: 8)
        let ex = [500, 300, 200, 200, 200]
        // free 150 < e = 200: the oldest exchange (500) brings room, nothing else leaves.
        let p = CompactionStep.plan(path: .inPlace, free: 150, fixed: 700, exchanges: ex, notes: [], x)
        XCTAssertTrue(p.due)
        XCTAssertEqual(p.leaving, 1)
        XCTAssertEqual(p.build, 0)
        // Enough room: nothing to do.
        XCTAssertFalse(CompactionStep.plan(path: .inPlace, free: 200, fixed: 700, exchanges: ex, notes: [], x).due)
        // Small oldest exchanges: as many as it takes, never the newest.
        let small = CompactionStep.plan(path: .inPlace, free: 0, fixed: 700, exchanges: [50, 50, 50, 50, 200], notes: [], x)
        XCTAssertEqual(small.leaving, 4)
        let all = CompactionStep.plan(path: .inPlace, free: 0, fixed: 700, exchanges: [10, 10, 200], notes: [], x)
        XCTAssertEqual(all.leaving, 2)
    }

    func testRemoteHasNoBuildAndMovesEveryCoveredExchange() {
        let x = m(e: 200, v: 0, b: 0)
        let p = CompactionStep.plan(path: .remote, free: 150, fixed: 700, exchanges: [200, 200, 200, 200], notes: [40, 40], x)
        XCTAssertTrue(p.due)
        XCTAssertEqual(p.build, 0)
        XCTAssertEqual(p.leaving, 2)
        XCTAssertFalse(CompactionStep.plan(path: .remote, free: 200, fixed: 700, exchanges: [200, 200], notes: [], x).due)
    }

    func testTheTriggerFollowsEveryMeasuredInput() {
        let ex = Array(repeating: 200, count: 30)
        func due(free: Int, v: Double, b: Double, e: Double = 200) -> Bool {
            CompactionStep.plan(path: .sharedCells, free: free, fixed: 760, exchanges: ex, notes: [], m(e: e, v: v, b: b)).due
        }
        // The same free cells are enough with fast reading and long breaks, and not with slow reading and short ones.
        let free = 11000
        XCTAssertFalse(due(free: free, v: 400, b: 8))
        XCTAssertTrue(due(free: free, v: 100, b: 8))
        XCTAssertTrue(due(free: free, v: 400, b: 1.5))
        XCTAssertTrue(due(free: 3000, v: 400, b: 8))
        // v·b ≤ e: the threshold is the build alone.
        XCTAssertTrue(due(free: 760 + 6000 - 1, v: 25, b: 8))
        XCTAssertFalse(due(free: 760 + 6000 + 1, v: 25, b: 8))
    }

    /// No turn on a full window re-reads it: while the step is not due the free cells are at least its threshold (so at least one more exchange fits
    /// without the fitter cutting the prefix), and when it falls due the build and the exchanges landing meanwhile still fit in the cells that are left.
    func testAWindowFillingUpAlwaysHasRoomForTheNextTurnAndForTheBuild() {
        let x = m(e: 200, v: 120, b: 8)
        let H = 35_944, fixed = 760
        for path in [StepPath.sharedCells, .secondContext] {
            var due: CompactionStep.Plan?
            var n = 1
            while n * 200 <= H, due == nil {
                let p = CompactionStep.plan(path: path, free: H - n * 200, fixed: fixed, exchanges: Array(repeating: 200, count: n), notes: [], x)
                if p.due { due = p } else { XCTAssertGreaterThanOrEqual(Double(H - n * 200), max(p.threshold, 200), "\(path): room for the next exchange while the step is not due") }
                n += 1
            }
            let p = try! XCTUnwrap(due, "\(path): the window does not fill up without a step")
            XCTAssertGreaterThanOrEqual(H - (n - 1) * 200 + 200, Int(p.threshold) - 200 * 0 - 200, "\(path): at the trigger the cells left cover the build")
            XCTAssertGreaterThan(p.leaving, 0, "\(path): the step moves the window start forward, so the swapped prompt is shorter than the window")
            XCTAssertLessThan(p.build, (n - 1) * 200 + 760, "\(path): what is built is smaller than the window it replaces")
        }
    }
}
