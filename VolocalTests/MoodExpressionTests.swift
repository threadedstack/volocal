import XCTest
@testable import Volocal

/// F02: the 33-mood expression table.
// target: sim (pure value logic)
final class MoodExpressionTests: XCTestCase {
    typealias F = ExpressionParams.Field

    /// Sum over fields of |a-b| / field span (so every lane weighs by how far it can move).
    private func distance(_ a: ExpressionParams, _ b: ExpressionParams) -> Float {
        var d: Float = 0
        for f in F.allCases { d += abs(a[f] - b[f]) / (f.range.upperBound - f.range.lowerBound) }
        return d
    }

    /// The design: which extras each mood lights up (and no mood outside this table may light any).
    private let designedExtras: [Mood: Set<F>] = [
        .joyful: [.blush, .sparkles], .excited: [.sparkles], .warm: [.blush], .love: [.blush, .hearts],
        .curious: [.question], .confused: [.question], .surprised: [.question], .amazed: [.sparkles],
        .scared: [.sweat], .anxious: [.sweat], .sad: [.tears], .angry: [.angerMark], .annoyed: [.angerMark],
        .frustrated: [.sweat, .angerMark], .embarrassed: [.blush, .sweat], .shy: [.blush],
        .proud: [.sparkles], .playful: [.sparkles], .sleepy: [.zzz],
    ]

    func testEveryMoodHasADistinctValidEntryAtAllIntensities() {
        XCTAssertEqual(Mood.allCases.count, 33)
        var minD = Float.greatestFiniteMagnitude; var pair = ""
        for (i, a) in Mood.allCases.enumerated() {
            for iv in 1...3 {
                let p = a.expression(intensity: iv)
                XCTAssertTrue(p.isValid, "\(a) i\(iv)")
            }
            for b in Mood.allCases[(i + 1)...] {
                let d = distance(a.expression(), b.expression())
                if d < minD { minD = d; pair = "\(a)/\(b)" }
            }
        }
        print("[mood] min pairwise distance=\(minD) pair=\(pair) moods=\(Mood.allCases.count)")
        XCTAssertGreaterThanOrEqual(minD, 0.3, pair)
    }

    func testIntensityGrowsFromNeutralForEveryNonNeutralMood() {
        for m in Mood.allCases where m != .neutral {
            let d = (1...3).map { distance(m.expression(intensity: $0), .neutral) }
            XCTAssertLessThan(d[0], d[1], "\(m)")
            XCTAssertLessThan(d[1], d[2], "\(m)")
        }
        XCTAssertEqual(Mood.neutral.expression(intensity: 3), .neutral)
    }

    func testExtrasOnlyWhereDesigned() {
        for m in Mood.allCases {
            let lit = Set(F.allCases.filter { $0.isExtra && MoodExpressions.params(for: m)[$0] > 0 })
            XCTAssertEqual(lit, designedExtras[m] ?? [], "\(m)")
            XCTAssertEqual(Set(m.meta.extras), lit, "\(m)")
        }
    }

    func testMetaIsInSpringRangeAndBlinkRateMatches() {
        for m in Mood.allCases {
            XCTAssertTrue((ExpressionSpring.minSettleMs...ExpressionSpring.maxSettleMs).contains(m.meta.settleMs), "\(m)")
            XCTAssertEqual(m.meta.defaultBlinkRate, MoodExpressions.params(for: m).blinkRate)
        }
        XCTAssertLessThan(Mood.surprised.meta.settleMs, Mood.sleepy.meta.settleMs)
    }

    func testSignatureFeatures() {
        let p = { MoodExpressions.params(for: $0) }
        let n = ExpressionParams.neutral
        // angry: lids angled inward, brows low, red tint
        XCTAssertGreaterThan(p(.angry).lidTilt, 0.5); XCTAssertLessThan(p(.angry).browY, -0.3)
        XCTAssertGreaterThan(p(.angry).tintR, p(.angry).tintG + 0.5)
        // sad: outer lids drooped, darker glow
        XCTAssertLessThan(p(.sad).lidTilt, -0.4); XCTAssertLessThan(p(.sad).glow, n.glow)
        // sleepy: upper lid about 60% closed, slow blink
        XCTAssertEqual(p(.sleepy).upperLid, 0.6, accuracy: 0.05); XCTAssertLessThan(p(.sleepy).blinkRate, 0.5)
        // skeptical / confused / mischievous: asymmetric
        for m in [Mood.skeptical, .confused, .mischievous] {
            let q = p(m); XCTAssertNotEqual(q.left, q.right, "\(m)")
        }
        XCTAssertEqual(p(.happy).left, p(.happy).right)
        // embarrassed / shy: gaze down and aside
        for m in [Mood.embarrassed, .shy] { XCTAssertGreaterThan(p(m).gazeY, 0.3); XCTAssertLessThan(p(m).gazeX, -0.3) }
        // scared: wide, trembling, small pupils
        XCTAssertGreaterThan(p(.scared).eyeH, 1.3); XCTAssertGreaterThan(p(.scared).tremble, 0.5)
        XCTAssertLessThan(p(.scared).pupil, 0.6)
        // love: big pupils/hearts and pink tint
        XCTAssertEqual(p(.love).hearts, 1); XCTAssertGreaterThan(p(.love).tintR, p(.love).tintG)
        // thinking: gaze up
        XCTAssertLessThan(p(.thinking).gazeY, -0.4)
        // surprised/amazed are the widest eyes
        XCTAssertGreaterThan(p(.surprised).eyeH, 1.4); XCTAssertGreaterThan(p(.amazed).eyeH, 1.4)
        // silly: cross-eyed approximation (eyes drawn together, up-gaze) with wobble
        XCTAssertLessThan(p(.silly).eyeSpacing, 0.9); XCTAssertGreaterThan(p(.silly).wobble, 0.5)
        // lonely: small and dim
        XCTAssertLessThan(p(.lonely).eyeH, 0.9); XCTAssertLessThan(p(.lonely).glow, 0.3)
    }
}
