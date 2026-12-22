import SwiftUI
import XCTest
@testable import Volocal

/// F08: the face fitted to a canvas of any shape.
// target: sim (pure layout math and one image render; no model, audio, thermal, lock or performance dependency)
@MainActor
final class FaceLayoutTests: XCTestCase {
    private let landscapes = [CGSize(width: 926, height: 428), CGSize(width: 844, height: 390), CGSize(width: 667, height: 375)]

    func testTallCanvasUsesItsFullWidth() {
        for size in [CGSize(width: 428, height: 926), CGSize(width: 62, height: 100), CGSize(width: 155, height: 250)] {
            let l = FaceLayout(size)
            XCTAssertEqual(l.W, size.width)
            XCTAssertEqual(l.x0, 0)
            XCTAssertEqual(l.cy, size.height * FaceShapes.eyeCenterY)
        }
    }

    func testWideCanvasFitsTheFaceByHeightAndCentresIt() {
        for size in landscapes {
            let l = FaceLayout(size)
            XCTAssertEqual(l.W, size.height / 1.2, accuracy: 0.001)
            XCTAssertEqual(l.x0 + l.W / 2, size.width / 2, accuracy: 0.001)
            let canvas = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5)
            XCTAssertTrue(canvas.contains(FaceShapes.eyeRegion(in: size)), "eye region in \(size)")
            for f in ExpressionParams.Field.allCases where f.isExtra {
                XCTAssertTrue(canvas.contains(FaceExtras.region(f, in: size)), "\(f) in \(size)")
            }
        }
    }

    func testEyesOfEveryMoodStayInsideTheEyeSpan() {
        for mood in Mood.allCases {
            for i in 1...3 {
                XCTAssertLessThanOrEqual(FaceShapes.eyeEdge(mood.expression(intensity: i)), FaceLayout.eyeHalfSpan, "\(mood) at \(i)")
            }
        }
    }

    func testSidePanelsHaveRoomOnEveryPhone() {
        XCTAssertEqual(FaceLayout.sideWidth(canvas: landscapes[0], inset: 47), 258, accuracy: 1)
        XCTAssertEqual(FaceLayout.sideWidth(canvas: landscapes[1], inset: 47), 230, accuracy: 1)
        XCTAssertEqual(FaceLayout.sideWidth(canvas: landscapes[2], inset: 0), 194, accuracy: 1)
    }

    func testLandscapeRenderIsBlackAtTheCornersWithLitEyes() throws {
        let size = landscapes[0]
        var p = ExpressionParams.neutral
        p.tears = 1; p.blush = 1; p.hearts = 1; p.sweat = 1; p.zzz = 1; p.question = 1; p.angerMark = 1; p.sparkles = 1
        let scratch = FaceScratch()
        let accent = FaceController.parse("#4FC3F7")
        let view = Canvas(opaque: true, rendersAsynchronously: false) { ctx, sz in
            FaceShapes.draw(&ctx, size: sz, p: p, accent: accent, now: 1.0, scratch: scratch)
        }.frame(width: size.width, height: size.height)
        let r = ImageRenderer(content: view)
        r.scale = 1
        let px = HarnessCommandsFace.Pixels(try XCTUnwrap(r.cgImage))
        for (x, y) in [(0, 0), (px.width - 1, 0), (0, px.height - 1), (px.width - 1, px.height - 1)] {
            XCTAssertEqual(px.hex(x, y), "#000000")
        }
        XCTAssertGreaterThan(px.meanLuminance(FaceShapes.eyeRegion(in: size)), 0.05)
        // Nothing of the face is drawn in the outer strips beside the column (the column is 357 pt of 926).
        XCTAssertLessThan(px.meanLuminance(CGRect(x: 0, y: 0, width: 200, height: size.height)), 0.001)
        XCTAssertLessThan(px.meanLuminance(CGRect(x: 726, y: 0, width: 200, height: size.height)), 0.001)
    }
}
