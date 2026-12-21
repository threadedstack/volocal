import SwiftUI
import XCTest
@testable import Volocal

/// F05: extras (tears, blush, hearts, sparkles, sweat, Zzz, ?, anger mark).
// target: sim (pure drawing and slot arithmetic)
@MainActor
final class ExtrasTests: XCTestCase {
    private typealias F = ExpressionParams.Field
    private let size = CGSize(width: 428, height: 926)

    private func render(_ p: ExpressionParams, now: Double = 3.3) throws -> HarnessCommandsFace.Pixels {
        let scratch = FaceScratch()
        let accent = FaceController.parse("#4FC3F7")
        let view = Canvas(opaque: true, rendersAsynchronously: false) { ctx, sz in
            FaceShapes.draw(&ctx, size: sz, p: p, accent: accent, now: now, scratch: scratch)
        }.frame(width: size.width, height: size.height)
        let r = ImageRenderer(content: view); r.scale = 1
        return HarnessCommandsFace.Pixels(try XCTUnwrap(r.cgImage))
    }

    func testSlotsNeverExceedCapacityAndAreOffAtZero() {
        for f in F.allCases where f.isExtra {
            XCTAssertEqual(FaceExtras.liveSlots(f, intensity: 0), 0, "\(f) off at 0")
            var i: Float = 0
            while i <= 1.5 {
                let n = FaceExtras.liveSlots(f, intensity: i)
                XCTAssertLessThanOrEqual(n, FaceExtras.capacity(f), "\(f)@\(i)")
                i += 0.05
            }
            XCTAssertEqual(FaceExtras.liveSlots(f, intensity: 1), FaceExtras.capacity(f))
        }
        // A slot recycles when its phase wraps: always inside 0..<1, over a long run.
        for t in stride(from: 0.0, to: 600.0, by: 7.31) {
            for s in 0..<6 { let u = FaceExtras.phase(slot: s, count: 6, speed: 0.22, now: t); XCTAssertTrue(u >= 0 && u < 1) }
        }
    }

    func testMoodsWithoutExtrasDrawNone() {
        for m in Mood.allCases where m.meta.extras.isEmpty {
            let p = m.expression(intensity: 3)
            for f in F.allCases where f.isExtra { XCTAssertEqual(FaceExtras.liveSlots(f, intensity: p[f]), 0, "\(m) \(f)") }
        }
    }

    /// Every extra changes pixels inside its region against the same frame with the extra forced to 0.
    func testEachExtraPaintsItsRegion() throws {
        let cases: [(Mood, F)] = [(.sad, .tears), (.love, .hearts), (.love, .blush), (.scared, .sweat), (.sleepy, .zzz),
                                  (.confused, .question), (.angry, .angerMark), (.amazed, .sparkles)]
        for (mood, f) in cases {
            let on = mood.expression(intensity: 3)
            XCTAssertGreaterThan(on[f], 0, "\(mood) \(f) lane")
            var off = on; off[f] = 0
            let rect = FaceExtras.region(f, in: size)
            // Particles move: take the best of a few phases so an unlucky instant cannot hide an extra.
            var best = 0.0
            if let dir = ProcessInfo.processInfo.environment["EXTRAS_OUT"] {
                let r = ImageRenderer(content: Canvas(opaque: true, rendersAsynchronously: false) { ctx, sz in
                    FaceShapes.draw(&ctx, size: sz, p: on, accent: FaceController.parse("#4FC3F7"), now: 3.7, scratch: FaceScratch())
                }.frame(width: size.width, height: size.height))
                r.scale = 1
                if let cg = r.cgImage, let d = UIImage(cgImage: cg).pngData() { try d.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(mood.rawValue)-\(f).png")) }
            }
            for t in [1.1, 2.3, 3.7, 5.2] { best = max(best, try render(on, now: t).rmse(try render(off, now: t), rect)) }
            XCTAssertGreaterThan(best, 0.01, "\(mood): \(f) paints nothing in its region")
        }
    }

    func testExtrasOffMeansIdenticalFrame() throws {
        var p = Mood.happy.expression(intensity: 2)
        for f in F.allCases where f.isExtra { p[f] = 0 }
        let a = try render(p), b = try render(p)
        XCTAssertEqual(a.rmse(b, CGRect(x: 0, y: 0, width: a.width, height: a.height)), 0)
    }
}
