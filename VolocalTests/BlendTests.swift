import XCTest
@testable import Volocal

/// F01: ExpressionParams layout, ranges and blending math.
// target: sim (no model, audio, thermal, lock or performance dependency)
final class BlendTests: XCTestCase {
    /// Deterministic pseudo-random pose within valid ranges.
    private func pose(seed: UInt64) -> ExpressionParams {
        var s = seed &* 6364136223846793005 &+ 1442695040888963407
        var p = ExpressionParams()
        for f in ExpressionParams.Field.allCases {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let u = Float((s >> 40) & 0xFFFF) / 65535
            let r = f.range
            p[f] = r.lowerBound + (r.upperBound - r.lowerBound) * u
        }
        return p
    }

    func testLayoutIsFixedPOD() {
        XCTAssertEqual(MemoryLayout<ExpressionParams>.size, 160)
        XCTAssertTrue(_isPOD(ExpressionParams.self))
        XCTAssertTrue(_isPOD(ExpressionSpring.self))
        XCTAssertEqual(ExpressionParams.Field.allCases.count, ExpressionParams.Field.count)
        XCTAssertGreaterThanOrEqual(ExpressionParams.Field.count, 38)
        XCTAssertLessThanOrEqual(ExpressionParams.Field.count, 40)
    }

    func testNeutralIsValidAndWithinRanges() {
        XCTAssertTrue(ExpressionParams().isValid)
        XCTAssertEqual(ExpressionParams(), ExpressionParams.neutral)
        for f in ExpressionParams.Field.allCases {
            XCTAssertLessThanOrEqual(f.range.lowerBound, f.range.upperBound, "\(f)")
            XCTAssertTrue(f.range.contains(f.neutral), "\(f)")
            if f.isExtra { XCTAssertEqual(f.neutral, 0); XCTAssertEqual(f.range, 0...1) }
        }
    }

    func testNamedAccessorsMatchSubscript() {
        var p = ExpressionParams()
        p.browAngle = 0.4; p.tears = 0.7; p.dBrowY = -0.2; p.eyeSpacing = 1.2; p.sparkles = 0.9
        XCTAssertEqual(p[.browAngle], 0.4); XCTAssertEqual(p[.tears], 0.7)
        XCTAssertEqual(p[.dBrowY], -0.2); XCTAssertEqual(p[.eyeSpacing], 1.2); XCTAssertEqual(p[.sparkles], 0.9)
        // every field is independent: set each to a distinct value and read back
        var q = ExpressionParams()
        for f in ExpressionParams.Field.allCases { q[f] = Float(f.rawValue) * 0.001 }
        for f in ExpressionParams.Field.allCases { XCTAssertEqual(q[f], Float(f.rawValue) * 0.001, "\(f)") }
    }

    func testLeftRightDelta() {
        var p = ExpressionParams()
        XCTAssertEqual(p.left, p.right, "symmetric by default")
        p.browY = 0.1; p.dBrowY = 0.3; p.dUpperLid = 0.2
        XCTAssertEqual(p.left.browY, 0.4, accuracy: 1e-6); XCTAssertEqual(p.right.browY, -0.2, accuracy: 1e-6)
        XCTAssertEqual(p.left.upperLid, 0.2, accuracy: 1e-6); XCTAssertEqual(p.right.upperLid, 0, accuracy: 1e-6)
        p.dBrowY = 1; p.browY = 1  // overflow clamps to the valid range
        XCTAssertEqual(p.left.browY, 1)
        XCTAssertEqual(p.right.browY, 0, accuracy: 1e-6)
    }

    func testLerpEndpointsAndMidpoint() {
        let a = pose(seed: 1), b = pose(seed: 2)
        XCTAssertEqual(ExpressionParams.lerp(a, b, 0), a)
        XCTAssertEqual(ExpressionParams.lerp(a, b, 1), b)
        XCTAssertEqual(ExpressionParams.lerp(a, b, -3), a, "t clamps")
        XCTAssertEqual(ExpressionParams.lerp(a, b, 9), b)
        let m = ExpressionParams.lerp(a, b, 0.5)
        for f in ExpressionParams.Field.allCases { XCTAssertEqual(m[f], (a[f] + b[f]) / 2, accuracy: 1e-5, "\(f)") }
        XCTAssertTrue(m.isValid)
    }

    func testIntensityFactorsAndMonotonic() {
        XCTAssertEqual(ExpressionParams.intensityFactor(1), 0.55)
        XCTAssertEqual(ExpressionParams.intensityFactor(2), 1.0)
        XCTAssertEqual(ExpressionParams.intensityFactor(3), 1.45)
        XCTAssertEqual(ExpressionParams.intensityFactor(0), 0.55); XCTAssertEqual(ExpressionParams.intensityFactor(9), 1.45)
        for seed in 1...20 {
            // poses with moderate deviation so intensity 3 does not saturate the clamp
            let p = ExpressionParams.lerp(.neutral, pose(seed: UInt64(seed)), 0.4)
            let n = ExpressionParams.neutral
            let s1 = p.scaled(by: 1), s2 = p.scaled(by: 2), s3 = p.scaled(by: 3)
            XCTAssertEqual(s2, p.clamped())
            for f in ExpressionParams.Field.allCases {
                let d1 = abs(s1[f] - n[f]), d2 = abs(s2[f] - n[f]), d3 = abs(s3[f] - n[f])
                XCTAssertLessThanOrEqual(d1, d2 + 1e-5, "\(f) seed \(seed)")
                XCTAssertLessThanOrEqual(d2, d3 + 1e-5, "\(f) seed \(seed)")
                // direction preserved
                XCTAssertGreaterThanOrEqual((s3[f] - n[f]) * (p[f] - n[f]), -1e-6)
            }
            XCTAssertTrue(s1.isValid && s3.isValid)
        }
        let neutralScaled = ExpressionParams.neutral.scaled(by: 3)
        XCTAssertEqual(neutralScaled, ExpressionParams.neutral, "no deviation, nothing to scale")
    }

    func testScalingClampsToRange() {
        var p = ExpressionParams()
        p.upperLid = 0.9; p.eyeW = 1.7; p.tears = 0.9; p.mouthCurve = -0.9
        let s = p.scaled(by: 3)
        XCTAssertEqual(s.upperLid, 1); XCTAssertEqual(s.eyeW, 1.8, accuracy: 1e-6)
        XCTAssertEqual(s.tears, 1); XCTAssertEqual(s.mouthCurve, -1)
        XCTAssertTrue(s.isValid)
    }

    func testClampingRepairsOutOfRangeAndNaNFreeInputs() {
        var p = ExpressionParams()
        for f in ExpressionParams.Field.allCases { p[f] = 100 }
        XCTAssertTrue(p.clamped().isValid)
        for f in ExpressionParams.Field.allCases { XCTAssertEqual(p.clamped()[f], f.range.upperBound) }
        for f in ExpressionParams.Field.allCases { p[f] = -100 }
        for f in ExpressionParams.Field.allCases { XCTAssertEqual(p.clamped()[f], f.range.lowerBound) }
        XCTAssertFalse(p.isValid)
    }

    func testLayering() {
        var base = ExpressionParams(); base.upperLid = 0.3; base.browY = 0.2
        var phase = ExpressionParams(); phase.upperLid = 0.2; phase.gazeY = -0.5
        var react = ExpressionParams(); react.upperLid = 0.6; react.eyeW = 1.3
        let l = ExpressionParams.layered(base: base, phase: phase, reaction: react)
        XCTAssertEqual(l.upperLid, 1, accuracy: 1e-6)         // 0.3 + 0.2 + 0.6 -> clamped 1.0
        XCTAssertEqual(l.gazeY, -0.5, accuracy: 1e-6); XCTAssertEqual(l.eyeW, 1.3, accuracy: 1e-6)
        XCTAssertEqual(l.browY, 0.2, accuracy: 1e-6)
        XCTAssertEqual(ExpressionParams.layered(base: base, phase: phase, reaction: react, phaseWeight: 0, reactionWeight: 0), base)
        XCTAssertEqual(ExpressionParams.layered(base: base, phase: .neutral, reaction: .neutral), base)
        let half = ExpressionParams.layered(base: base, phase: phase, reaction: .neutral, phaseWeight: 0.5)
        XCTAssertEqual(half.upperLid, 0.4, accuracy: 1e-6)
    }

    // MARK: spring

    /// Simulates a step from `from` to `to` with jittered frame times and returns the settle time in ms
    /// (first moment every field is within 2% of its initial distance, and stays there).
    private func settleMs(settle: Float, from: ExpressionParams, to: ExpressionParams, jitterSeed: UInt64) -> Float {
        var spring = ExpressionSpring(settleMs: settle)
        var p = from
        var s = jitterSeed
        var t: Float = 0
        var settledAt: Float? = nil
        var i = 0
        while t < 2.0 {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let dt = (8 + Float((s >> 33) % 26)) / 1000      // 8...33 ms
            spring.step(&p, target: to, dt: dt)
            t += dt; i += 1
            var ok = true
            for f in ExpressionParams.Field.allCases {
                let d0 = abs(from[f] - to[f]), e = abs(p[f] - to[f])
                if e > 0.02 * d0 + 1e-6 { ok = false; break }
            }
            if ok { if settledAt == nil { settledAt = t } } else { settledAt = nil }
        }
        return (settledAt ?? .infinity) * 1000
    }

    func testSpringConvergesInExpectedTimeWithJitter() {
        let to = pose(seed: 7)
        var fastMax: Float = 0, slowMax: Float = 0, fastMin = Float.infinity, slowMin = Float.infinity
        for seed in 1...25 {
            let f = settleMs(settle: 150, from: .neutral, to: to, jitterSeed: UInt64(seed))
            let s = settleMs(settle: 400, from: .neutral, to: to, jitterSeed: UInt64(seed + 100))
            fastMax = max(fastMax, f); fastMin = min(fastMin, f); slowMax = max(slowMax, s); slowMin = min(slowMin, s)
            XCTAssertTrue(f.isFinite && s.isFinite)
        }
        print("[blend] settle fast=\(Int(fastMax))ms (min \(Int(fastMin))) slow=\(Int(slowMax))ms (min \(Int(slowMin))) jitter=8-33ms")
        // 2% settle is the spring's own time; jitter can only quantise it up by one frame.
        XCTAssertGreaterThanOrEqual(fastMin, 150 * 0.85); XCTAssertLessThanOrEqual(fastMax, 150 + 34)
        XCTAssertGreaterThanOrEqual(slowMin, 400 * 0.85); XCTAssertLessThanOrEqual(slowMax, 400 + 34)
        XCTAssertGreaterThanOrEqual(fastMin, 150 * 0.85); XCTAssertLessThanOrEqual(slowMax, 434)
    }

    func testSpringSettleClampedToRange() {
        let to = pose(seed: 3)
        let tooFast = settleMs(settle: 20, from: .neutral, to: to, jitterSeed: 5)
        let tooSlow = settleMs(settle: 5000, from: .neutral, to: to, jitterSeed: 5)
        XCTAssertGreaterThanOrEqual(tooFast, 150 * 0.85)
        XCTAssertLessThanOrEqual(tooSlow, 434)
    }

    func testSpringNoOvershootFromRest() {
        var spring = ExpressionSpring(settleMs: 250)
        var p = ExpressionParams.neutral
        var to = ExpressionParams(); to.upperLid = 0.8; to.eyeW = 1.5; to.tears = 1
        for _ in 0..<120 {
            spring.step(&p, target: to, dt: 1.0 / 60)
            XCTAssertLessThanOrEqual(p.upperLid, 0.8 + 1e-5)
            XCTAssertLessThanOrEqual(p.eyeW, 1.5 + 1e-5)
            XCTAssertTrue(p.isValid)
        }
        XCTAssertEqual(p.upperLid, 0.8, accuracy: 1e-3)
    }

    func testSpringStableAtLargeAndZeroDt() {
        var spring = ExpressionSpring(settleMs: 150)
        var p = ExpressionParams.neutral
        let to = pose(seed: 11)
        spring.step(&p, target: to, dt: 0)
        XCTAssertEqual(p, .neutral, "dt 0 is a no-op")
        for dt: Float in [1.0, 5.0, 0.0005, 0.25] {
            spring.step(&p, target: to, dt: dt)
            XCTAssertTrue(p.isValid)
        }
        for _ in 0..<200 { spring.step(&p, target: to, dt: 0.033) }
        XCTAssertLessThan(p.maxAbsDifference(to), 1e-3)
    }

    func testSpringRetargetMidFlightStaysContinuous() {
        var spring = ExpressionSpring(settleMs: 300)
        var p = ExpressionParams.neutral
        let a = pose(seed: 4), b = pose(seed: 5)
        for _ in 0..<8 { spring.step(&p, target: a, dt: 0.016) }
        let before = p
        spring.step(&p, target: b, dt: 0.016)
        XCTAssertLessThan(p.maxAbsDifference(before), 0.6, "retarget does not teleport")
        for _ in 0..<200 { spring.step(&p, target: b, dt: 0.016) }
        XCTAssertLessThan(p.maxAbsDifference(b), 1e-3)
    }

    func testSpringLongRunStaysValid() {
        var spring = ExpressionSpring(settleMs: 200)
        var p = ExpressionParams.neutral
        let to = pose(seed: 9)
        // Warm up, then run a long loop: the struct is POD so this is purely stack math; the test guards the
        // contract by exercising 200k steps and checking the result stays valid and finite.
        for i in 0..<200_000 { spring.step(&p, target: i & 1024 == 0 ? to : .neutral, dt: 0.016) }
        XCTAssertTrue(p.isValid)
    }
}
