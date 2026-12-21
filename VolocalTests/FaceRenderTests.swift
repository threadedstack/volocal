import SwiftUI
import XCTest
@testable import Volocal

/// F04: the face renderer on black. Renders moods through the real `FaceShapes.draw` into an image.
// target: sim (no model, audio, thermal, lock or performance dependency)
@MainActor
final class FaceRenderTests: XCTestCase {
    private let size = CGSize(width: 428, height: 926)
    private let accent = FaceController.parse("#4FC3F7")

    private func render(_ p: ExpressionParams) throws -> CGImage {
        let scratch = FaceScratch()
        let view = Canvas(opaque: true, rendersAsynchronously: false) { ctx, sz in
            FaceShapes.draw(&ctx, size: sz, p: p, accent: self.accent, now: 1.0, scratch: scratch)
        }.frame(width: size.width, height: size.height)
        let r = ImageRenderer(content: view)
        r.scale = 1
        return try XCTUnwrap(r.cgImage)
    }

    func testMoodsRenderBlackBackgroundGlowingEyesAndDiffer() throws {
        var hashes = Set<Int>()
        let dir = ProcessInfo.processInfo.environment["FACE_OUT"]
        for mood in [Mood.neutral, .happy, .angry, .sad, .surprised, .sleepy, .love, .skeptical] {
            let img = try render(mood.expression(intensity: 2))
            let px = HarnessCommandsFace.Pixels(img)
            for (x, y) in [(0, 0), (px.width - 1, 0), (0, px.height - 1), (px.width - 1, px.height - 1)] {
                XCTAssertEqual(px.hex(x, y), "#000000", "\(mood) corner")
            }
            let r = FaceShapes.eyeRegion(in: size)
            XCTAssertGreaterThan(px.meanLuminance(r), 0.05, "\(mood) eye region luminance")
            hashes.insert(img.dataProvider?.data.map { ($0 as Data).hashValue } ?? 0)
            if let dir, let data = UIImage(cgImage: img).pngData() { try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(mood.rawValue).png")) }
        }
        XCTAssertEqual(hashes.count, 8, "every mood renders a different image")
    }

    func testClosedEyeIsThinLineNotBlank() throws {
        var p = ExpressionParams.neutral
        p.upperLid = 1
        let px = HarnessCommandsFace.Pixels(try render(p))
        XCTAssertGreaterThan(px.meanLuminance(FaceShapes.eyeRegion(in: size)), 0.01)
    }
}
