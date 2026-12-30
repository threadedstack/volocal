import XCTest
@testable import Volocal

// target: sim
/// L3: the thinking look. Form classification, the chooser (form + mood -> look, never the same look twice), per-look face
/// parameters and motion, intensity growing with the wait, and the acknowledgement at utterance end.
@MainActor
final class ThinkingExpressionTests: XCTestCase {
    func testFormsFromTranscripts() {
        XCTAssertEqual(ThinkingForm.classify("What time is it in Tokyo?"), .question)
        XCTAssertEqual(ThinkingForm.classify("is the library open"), .question)
        XCTAssertEqual(ThinkingForm.classify("Set a timer for ten minutes"), .request)
        XCTAssertEqual(ThinkingForm.classify("Can you read that back to me?"), .request)
        XCTAssertEqual(ThinkingForm.classify("No, I meant the other one"), .correction)
        XCTAssertEqual(ThinkingForm.classify("Actually it was on Tuesday"), .correction)
        XCTAssertEqual(ThinkingForm.classify("Yesterday we went down to the lake and the dog jumped in"), .story)
        XCTAssertEqual(ThinkingForm.classify("I really like this song"), .statement)
        XCTAssertEqual(ThinkingForm.classify(""), .statement)
    }

    func testFormAndMoodDecideTheLook() {
        XCTAssertEqual(ThinkingChooser.choose(form: .question, mood: .neutral, previous: nil), .curious)
        XCTAssertEqual(ThinkingChooser.choose(form: .request, mood: .neutral, previous: nil), .focused)
        XCTAssertEqual(ThinkingChooser.choose(form: .correction, mood: .neutral, previous: nil), .concerned)
        XCTAssertEqual(ThinkingChooser.choose(form: .story, mood: .neutral, previous: nil), .amusedRecall)
        XCTAssertEqual(ThinkingChooser.choose(form: .statement, mood: .neutral, previous: nil), .pondering)
        // The mood tips a close call: a statement in a happy mood recalls with amusement, in a sad one it is concerned.
        XCTAssertEqual(ThinkingChooser.choose(form: .statement, mood: .happy, previous: nil), .amusedRecall)
        XCTAssertEqual(ThinkingChooser.choose(form: .statement, mood: .sad, previous: nil), .concerned)
    }

    func testNeverTheSameLookTwiceInARow() {
        for form in ThinkingForm.allCases {
            for mood in Mood.allCases {
                for prev in ThinkingExpression.allCases {
                    XCTAssertNotEqual(ThinkingChooser.choose(form: form, mood: mood, previous: prev), prev, "\(form) \(mood)")
                }
            }
        }
    }

    func testEveryLookIsReachable() {
        var seen = Set<ThinkingExpression>()
        for form in ThinkingForm.allCases { for mood in Mood.allCases { seen.insert(ThinkingChooser.choose(form: form, mood: mood, previous: nil)) } }
        XCTAssertEqual(seen, Set(ThinkingExpression.allCases))
    }

    func testEachLookHasItsOwnPoseAndStaysValid() {
        let base = ExpressionParams.neutral
        var poses = [ExpressionParams]()
        for e in ThinkingExpression.allCases {
            var p = base
            e.pose(&p, w: 1)
            XCTAssertTrue(p.clamped().isValid, "\(e)")
            XCTAssertGreaterThan(p.maxAbsDifference(base), 0.1, "\(e) differs from neutral")
            for q in poses { XCTAssertGreaterThan(p.maxAbsDifference(q), 0.1, "\(e) differs from the other looks") }
            poses.append(p)
        }
        func pose(_ e: ThinkingExpression) -> ExpressionParams { var p = base; e.pose(&p, w: 1); return p }
        XCTAssertLessThan(pose(.pondering).gazeX, -0.3); XCTAssertLessThan(pose(.pondering).gazeY, -0.3)
        XCTAssertGreaterThan(pose(.curious).eyeH, base.eyeH)
        XCTAssertGreaterThan(pose(.amusedRecall).mouthCurve, 0.3); XCTAssertLessThan(pose(.amusedRecall).eyeH, base.eyeH)
        XCTAssertLessThan(pose(.concerned).browAngle, -0.3)
        XCTAssertGreaterThan(pose(.focused).upperLid, 0.2); XCTAssertLessThan(abs(pose(.focused).gazeX), 0.05)
    }

    func testEachLookMovesOverTimeWithItsOwnLoop() {
        for e in ThinkingExpression.allCases {
            var moved: Float = 0
            for i in 0..<240 {
                var p = ExpressionParams.neutral
                e.pose(&p, w: 1)
                var q = p
                e.motion(&q, t: Float(i) / 60, w: 1)
                XCTAssertTrue(q.clamped().isValid, "\(e)")
                moved = max(moved, q.maxAbsDifference(p))
            }
            XCTAssertGreaterThan(moved, 0.02, "\(e) has a motion loop")
        }
    }

    func testTheLastMoodTagSurvivesTheRelaxToNeutral() {
        let (c, time) = make()
        c.apply(mood: .happy, intensity: 2)
        c.pipelineState(.listening); run(c, time, FaceController.relaxAfter + 1)
        XCTAssertEqual(c.mood, .neutral, "the face relaxed")
        c.utteranceEnded(form: .statement)
        c.pipelineState(.thinking); run(c, time, 0.1)
        XCTAssertEqual(c.thinking, .amusedRecall, "the choice still reads the happy tag")
    }

    func testIntensityGrowsWithTheWait() {
        let c = FaceController(clock: FaceClock(), seed: 1)
        XCTAssertEqual(c.thinkingWeight(0), FaceController.thinkingMinWeight, accuracy: 1e-5)
        XCTAssertGreaterThan(c.thinkingWeight(3), c.thinkingWeight(1))
        XCTAssertEqual(c.thinkingWeight(60), 1, accuracy: 1e-5)
        var p0 = ExpressionParams.neutral, p1 = ExpressionParams.neutral
        ThinkingExpression.pondering.pose(&p0, w: c.thinkingWeight(0)); ThinkingExpression.pondering.pose(&p1, w: c.thinkingWeight(6))
        XCTAssertGreaterThan(abs(p1.gazeX), abs(p0.gazeX))
    }

    private final class Time { var t = 1000.0 }
    private func make() -> (FaceController, Time) {
        let time = Time()
        var clock = FaceClock(); clock.wall = { time.t }
        return (FaceController(clock: clock, seed: 3), time)
    }
    private func run(_ c: FaceController, _ time: Time, _ s: Double) { for _ in 0..<Int(s * 60) { time.t += 1.0 / 60; _ = c.tick(now: time.t) } }

    func testUtteranceEndAcknowledgesBeforeThinkingAndChoosesFromTheForm() {
        let (c, time) = make()
        c.pipelineState(.listening); run(c, time, 0.2)
        c.utteranceEnded("What is the tallest mountain?")
        XCTAssertEqual(c.ackCount, 1)
        XCTAssertEqual(c.lastAck?.phase, .listening, "acknowledged while still listening")
        XCTAssertEqual(c.lastAck?.kind, .blink)
        XCTAssertNil(c.thinking, "the look starts when thinking starts")
        c.pipelineState(.thinking); run(c, time, 0.1)
        XCTAssertEqual(c.thinking, .curious)
        XCTAssertEqual(c.reactionStates().count, 1, "one acknowledgement, the transition does not add a second nod")
    }

    func testConsecutiveTurnsShowDifferentLooks() {
        let (c, time) = make()
        var shown = [ThinkingExpression]()
        for _ in 0..<6 {
            c.pipelineState(.listening); run(c, time, 0.3)
            c.utteranceEnded("What is the tallest mountain?")
            c.pipelineState(.thinking); run(c, time, 0.2)
            shown.append(try! XCTUnwrap(c.thinking))
            c.pipelineState(.speaking); run(c, time, 0.3)
            XCTAssertNil(c.thinking)
        }
        for i in 1..<shown.count { XCTAssertNotEqual(shown[i], shown[i - 1]) }
    }

    func testThinkingFaceMovesAndGrowsOverTheWait() {
        let (c, time) = make()
        c.idleMotion = false
        c.pipelineState(.listening); run(c, time, 0.5)
        c.utteranceEnded("Please turn the lights down")
        c.pipelineState(.thinking); run(c, time, 0.6)
        XCTAssertEqual(c.thinking, .focused)
        let early = c.output.upperLid
        run(c, time, 6)
        XCTAssertGreaterThan(c.output.upperLid, early, "lids settle lower as the wait grows")
    }
}
