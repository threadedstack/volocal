import Foundation

/// Per-mood behaviour that is not a pose (F02). `extras` is the set of extra lanes (tears, blush, ...) the
/// mood is designed to light up; every other extra must stay 0 in its pose.
struct MoodMeta: Equatable, Sendable {
    /// Spring settle time for moving INTO this mood, within `ExpressionSpring.minSettleMs...maxSettleMs`.
    let settleMs: Float
    let extras: [ExpressionParams.Field]
    /// Blink rate multiplier of the mood (equals the pose's `blinkRate`).
    let defaultBlinkRate: Float
}

/// F02: one hand-tuned `ExpressionParams` per canonical mood at intensity 2 (the baseline); intensity 1/3 come
/// from `ExpressionParams.scaled(by:)`. Sign conventions: `lidTilt` > 0 angles the lids inward-down (angry),
/// < 0 droops the outer corners (sad); `browAngle` > 0 inward-down, < 0 inner corners raised (worried);
/// `browY` > 0 raised; `gazeY` > 0 looks down; `mouthCurve` > 0 smiles. Left eye = base + d*, right = base - d*.
enum MoodExpressions {
    /// Exhaustive on purpose: adding a `Mood` case fails to compile until it has a pose.
    static func params(for mood: Mood) -> ExpressionParams {
        switch mood {
        case .neutral: return .neutral
        case .happy: return pose {
            $0.eyeH = 0.9; $0.lowerLid = 0.25; $0.corner = 0.8; $0.browY = 0.1
            $0.mouthCurve = 0.6; $0.mouthOpen = 0.1; $0.glow = 0.8; $0.tint(1, 1, 0.9)
        }
        case .joyful: return pose {
            $0.eyeH = 0.7; $0.lowerLid = 0.55; $0.corner = 0.9; $0.squash = 0.15; $0.blinkRate = 0.6
            $0.mouthCurve = 1; $0.mouthOpen = 0.45; $0.mouthWidth = 1.3; $0.glow = 1.1
            $0.tint(1, 0.95, 0.7); $0.blush = 0.3; $0.sparkles = 0.3
        }
        case .excited: return pose {
            $0.eyeW = 1.15; $0.eyeH = 1.3; $0.pupil = 1.25; $0.browY = 0.5; $0.blinkRate = 1.6; $0.blinkSpeed = 1.5
            $0.wobble = 0.35; $0.mouthCurve = 0.8; $0.mouthOpen = 0.5; $0.mouthWidth = 1.2; $0.glow = 1.2
            $0.tint(1, 0.9, 0.6); $0.sparkles = 0.6
        }
        case .warm: return pose {
            $0.eyeH = 0.85; $0.lowerLid = 0.15; $0.corner = 0.75; $0.browY = 0.05; $0.blinkRate = 0.8; $0.blinkSpeed = 0.7
            $0.mouthCurve = 0.35; $0.glow = 0.85; $0.tint(1, 0.9, 0.75); $0.blush = 0.25
        }
        case .love: return pose {
            $0.eyeH = 1.05; $0.lowerLid = 0.2; $0.pupil = 1.4; $0.browY = 0.2; $0.wobble = 0.1
            $0.mouthCurve = 0.55; $0.glow = 1.1; $0.tint(1, 0.55, 0.72); $0.blush = 0.6; $0.hearts = 1
        }
        case .curious: return pose {
            $0.eyeW = 1.05; $0.eyeH = 1.15; $0.pupil = 1.15; $0.browY = 0.35; $0.dBrowY = 0.25
            $0.lidTilt = -0.1; $0.dLidTilt = 0.3; $0.gazeX = 0.25; $0.gazeY = -0.2; $0.eyeSpacing = 1.08
            $0.mouthCurve = 0.1; $0.mouthOpen = 0.1; $0.mouthWidth = 0.8; $0.question = 0.6
        }
        case .thinking: return pose {
            $0.eyeH = 0.9; $0.upperLid = 0.15; $0.pupil = 0.9; $0.browY = 0.15; $0.dBrowY = 0.3
            $0.gazeX = 0.35; $0.gazeY = -0.6; $0.blinkRate = 0.7; $0.mouthCurve = -0.05; $0.mouthWidth = 0.6
        }
        case .confused: return pose {
            $0.dEyeH = 0.12; $0.dBrowY = 0.5; $0.dBrowAngle = 0.5; $0.dLidTilt = 0.3; $0.gazeX = -0.2; $0.gazeY = -0.2
            $0.wobble = 0.15; $0.mouthCurve = -0.2; $0.mouthWidth = 0.7; $0.tint(0.95, 0.95, 1); $0.question = 1
        }
        case .skeptical: return pose {
            $0.upperLid = 0.3; $0.dUpperLid = 0.35; $0.dEyeH = -0.15; $0.browY = 0.0; $0.dBrowY = 0.7; $0.browAngle = 0.1
            $0.gazeX = 0.3; $0.blinkRate = 0.6; $0.mouthCurve = -0.1; $0.mouthWidth = 0.8
        }
        case .surprised: return pose {
            $0.eyeW = 1.2; $0.eyeH = 1.55; $0.pupil = 0.6; $0.browY = 0.85; $0.blinkRate = 0.2
            $0.mouthOpen = 0.7; $0.mouthWidth = 0.6; $0.glow = 1.1; $0.question = 0.5
        }
        case .amazed: return pose {
            $0.eyeW = 1.3; $0.eyeH = 1.5; $0.pupil = 1.5; $0.browY = 0.6; $0.blinkRate = 0.3
            $0.mouthCurve = 0.35; $0.mouthOpen = 0.5; $0.glow = 1.4; $0.tint(0.9, 0.95, 1); $0.sparkles = 1
        }
        case .scared: return pose {
            $0.eyeW = 1.15; $0.eyeH = 1.5; $0.pupil = 0.45; $0.browY = 0.5; $0.browAngle = -0.6; $0.squash = -0.15
            $0.blinkRate = 2.2; $0.blinkSpeed = 2; $0.tremble = 0.8; $0.glow = 0.35; $0.tint(0.85, 0.9, 1)
            $0.mouthCurve = -0.55; $0.mouthOpen = 0.3; $0.mouthWidth = 0.9; $0.sweat = 0.8
        }
        case .anxious: return pose {
            $0.eyeH = 1.15; $0.pupil = 0.65; $0.browY = 0.3; $0.browAngle = -0.45; $0.gazeX = 0.35
            $0.blinkRate = 2; $0.tremble = 0.35; $0.glow = 0.5; $0.tint(0.9, 0.95, 1)
            $0.mouthCurve = -0.3; $0.mouthWidth = 0.8; $0.sweat = 0.55
        }
        case .sad: return pose {
            $0.eyeH = 0.85; $0.corner = 0.6; $0.upperLid = 0.3; $0.lidTilt = -0.7; $0.browY = -0.1; $0.browAngle = -0.6
            $0.gazeY = 0.45; $0.blinkRate = 0.6; $0.blinkSpeed = 0.6; $0.glow = 0.35; $0.tint(0.7, 0.8, 1)
            $0.mouthCurve = -0.7; $0.mouthWidth = 0.8; $0.tears = 0.8
        }
        case .disappointed: return pose {
            $0.eyeH = 0.9; $0.upperLid = 0.35; $0.lidTilt = -0.45; $0.browY = -0.25; $0.browAngle = -0.35
            $0.gazeX = -0.2; $0.gazeY = 0.55; $0.squash = -0.1; $0.blinkRate = 0.7; $0.blinkSpeed = 0.7
            $0.glow = 0.45; $0.tint(0.8, 0.85, 0.95); $0.mouthCurve = -0.45
        }
        case .lonely: return pose {
            $0.eyeW = 0.8; $0.eyeH = 0.8; $0.lidTilt = -0.35; $0.browAngle = -0.3; $0.gazeX = 0.3; $0.gazeY = 0.6
            $0.eyeSpacing = 0.9; $0.blinkRate = 0.5; $0.blinkSpeed = 0.6; $0.glow = 0.2; $0.tint(0.6, 0.7, 0.95)
            $0.mouthCurve = -0.25; $0.mouthWidth = 0.6
        }
        case .angry: return pose {
            $0.eyeH = 0.8; $0.upperLid = 0.4; $0.lidTilt = 0.9; $0.pupil = 0.7; $0.browY = -0.6; $0.browAngle = 0.9
            $0.blinkRate = 0.5; $0.tremble = 0.2; $0.glow = 1.1; $0.tint(1, 0.3, 0.25)
            $0.mouthCurve = -0.5; $0.mouthWidth = 1.1; $0.angerMark = 1
        }
        case .annoyed: return pose {
            $0.eyeH = 0.85; $0.upperLid = 0.45; $0.lidTilt = 0.35; $0.browY = -0.25; $0.browAngle = 0.4; $0.gazeX = 0.35
            $0.blinkRate = 0.6; $0.tint(1, 0.7, 0.55); $0.mouthCurve = -0.3; $0.mouthWidth = 0.9; $0.angerMark = 0.35
        }
        case .frustrated: return pose {
            $0.upperLid = 0.3; $0.lidTilt = 0.6; $0.browY = -0.4; $0.browAngle = 0.65; $0.squash = 0.1
            $0.blinkRate = 1.4; $0.wobble = 0.2; $0.tremble = 0.35; $0.tint(1, 0.5, 0.4)
            $0.mouthCurve = -0.4; $0.mouthOpen = 0.25; $0.sweat = 0.2; $0.angerMark = 0.6
        }
        case .determined: return pose {
            $0.eyeH = 0.85; $0.upperLid = 0.35; $0.lowerLid = 0.1; $0.lidTilt = 0.5; $0.pupil = 1.1
            $0.browY = -0.3; $0.browAngle = 0.5; $0.blinkRate = 0.4; $0.glow = 1; $0.tint(1, 0.95, 0.85)
            $0.mouthCurve = 0.1; $0.mouthWidth = 0.9
        }
        case .embarrassed: return pose {
            $0.eyeH = 0.85; $0.upperLid = 0.15; $0.browY = 0.1; $0.browAngle = -0.3; $0.gazeX = -0.6; $0.gazeY = 0.5
            $0.squash = 0.3; $0.blinkRate = 1.6; $0.wobble = 0.2; $0.tint(1, 0.8, 0.8)
            $0.mouthCurve = -0.1; $0.mouthWidth = 0.6; $0.blush = 1; $0.sweat = 0.3
        }
        case .shy: return pose {
            $0.eyeW = 0.9; $0.eyeH = 0.8; $0.upperLid = 0.1; $0.browAngle = -0.2; $0.gazeX = -0.4; $0.gazeY = 0.4
            $0.eyeSpacing = 0.95; $0.squash = 0.15; $0.blinkRate = 1.2; $0.tint(1, 0.88, 0.9)
            $0.mouthCurve = 0.2; $0.mouthWidth = 0.6; $0.blush = 0.6
        }
        case .proud: return pose {
            $0.eyeH = 0.85; $0.upperLid = 0.3; $0.lowerLid = 0.1; $0.browY = 0.15; $0.browAngle = 0.1; $0.gazeY = -0.25
            $0.squash = -0.1; $0.blinkRate = 0.6; $0.glow = 1.1; $0.tint(1, 0.95, 0.75)
            $0.mouthCurve = 0.5; $0.mouthWidth = 1.1; $0.sparkles = 0.3
        }
        case .smug: return pose {
            $0.upperLid = 0.45; $0.dUpperLid = 0.1; $0.lidTilt = 0.2; $0.browY = 0.1; $0.dBrowY = 0.4
            $0.gazeX = 0.4; $0.gazeY = -0.1; $0.blinkRate = 0.5; $0.glow = 0.8; $0.tint(1, 0.92, 0.8)
            $0.mouthCurve = 0.45; $0.mouthWidth = 0.9
        }
        case .mischievous: return pose {
            $0.upperLid = 0.3; $0.dUpperLid = 0.45; $0.lidTilt = 0.35; $0.browAngle = 0.35; $0.dBrowY = 0.5
            $0.gazeX = 0.4; $0.wobble = 0.1; $0.blinkRate = 0.8; $0.glow = 0.9; $0.tint(0.9, 1, 0.8)
            $0.mouthCurve = 0.6; $0.mouthOpen = 0.15; $0.mouthWidth = 1.2
        }
        case .playful: return pose {
            $0.eyeH = 1.1; $0.lowerLid = 0.2; $0.browY = 0.35; $0.dBrowY = 0.15; $0.gazeX = 0.3; $0.gazeY = -0.2
            $0.squash = 0.1; $0.blinkRate = 1.3; $0.wobble = 0.45; $0.glow = 1; $0.tint(1, 0.95, 0.8)
            $0.mouthCurve = 0.7; $0.mouthOpen = 0.35; $0.mouthWidth = 1.1; $0.sparkles = 0.2
        }
        case .sleepy: return pose {
            $0.eyeH = 0.9; $0.upperLid = 0.6; $0.lidTilt = -0.15; $0.browY = -0.15; $0.gazeY = 0.3
            $0.blinkRate = 0.4; $0.blinkSpeed = 0.4; $0.glow = 0.3; $0.tint(0.8, 0.85, 1)
            $0.mouthCurve = -0.05; $0.mouthOpen = 0.15; $0.mouthWidth = 0.7; $0.zzz = 1
        }
        case .tired: return pose {
            $0.eyeH = 0.9; $0.upperLid = 0.4; $0.lowerLid = 0.15; $0.lidTilt = -0.25; $0.browY = -0.2; $0.gazeY = 0.25
            $0.squash = -0.15; $0.blinkRate = 0.6; $0.blinkSpeed = 0.5; $0.glow = 0.4; $0.tint(0.85, 0.88, 0.95)
            $0.mouthCurve = -0.2; $0.mouthWidth = 0.8
        }
        case .bored: return pose {
            $0.eyeH = 0.85; $0.upperLid = 0.5; $0.browY = -0.1; $0.gazeX = 0.5; $0.gazeY = -0.1; $0.squash = -0.05
            $0.blinkRate = 0.45; $0.blinkSpeed = 0.6; $0.glow = 0.4; $0.tint(0.9, 0.9, 0.9)
            $0.mouthCurve = -0.05; $0.mouthWidth = 0.8
        }
        case .relieved: return pose {
            $0.eyeH = 0.8; $0.corner = 0.8; $0.upperLid = 0.45; $0.lowerLid = 0.2; $0.browY = 0.1; $0.browAngle = -0.2
            $0.gazeY = 0.1; $0.squash = -0.05; $0.blinkRate = 0.7; $0.blinkSpeed = 0.6; $0.glow = 0.7
            $0.tint(0.9, 1, 0.95); $0.mouthCurve = 0.35; $0.mouthOpen = 0.3
        }
        case .silly: return pose {
            $0.dEyeH = 0.2; $0.dPupil = 0.35; $0.dBrowY = 0.3; $0.gazeY = -0.35; $0.eyeSpacing = 0.8
            $0.blinkRate = 1.5; $0.wobble = 0.8; $0.tint(0.9, 1, 0.85)
            $0.mouthCurve = 0.5; $0.mouthOpen = 0.5; $0.mouthWidth = 1.3
        }
        case .attentive: return pose {
            $0.eyeW = 1.1; $0.eyeH = 1.2; $0.pupil = 1.1; $0.browY = 0.3; $0.eyeSpacing = 0.97
            $0.blinkRate = 0.6; $0.glow = 1.05; $0.tint(0.95, 1, 1)
            $0.mouthCurve = 0.1; $0.mouthWidth = 0.85
        }
        }
    }

    /// Settle times: startle/anger snap in fast, droopy/slow moods ease in.
    static func meta(for mood: Mood) -> MoodMeta {
        let p = params(for: mood)
        return MoodMeta(settleMs: settleMs(mood), extras: ExpressionParams.Field.allCases.filter { $0.isExtra && p[$0] > 0 },
                        defaultBlinkRate: p.blinkRate)
    }

    private static func settleMs(_ mood: Mood) -> Float {
        switch mood {
        case .surprised, .amazed, .scared, .angry, .excited, .anxious: return 160
        case .sleepy, .tired, .sad, .lonely, .bored, .relieved, .disappointed: return 380
        case .neutral, .thinking, .attentive, .curious: return 250
        default: return 280
        }
    }

    private static func pose(_ build: (inout ExpressionParams) -> Void) -> ExpressionParams {
        var p = ExpressionParams.neutral
        build(&p)
        return p.clamped()
    }
}

private extension ExpressionParams {
    mutating func tint(_ r: Float, _ g: Float, _ b: Float) { tintR = r; tintG = g; tintB = b }
}

extension Mood {
    /// Intensity-2 pose scaled to `intensity` (1...3).
    func expression(intensity: Int = 2) -> ExpressionParams { MoodExpressions.params(for: self).scaled(by: intensity) }
    var meta: MoodMeta { MoodExpressions.meta(for: self) }
}
