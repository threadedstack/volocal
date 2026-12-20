import Foundation

/// F01: the face's full expression, as a plain-old-data value. 39 Float lanes stored in five `SIMD8<Float>`
/// vectors (no arrays, strings or classes; fixed 160-byte layout), so blending, springs and clamping are
/// vectorised, allocation-free, and iterable by lane index without key paths.
///
/// Eyes are symmetric by default. Asymmetry (skeptical brows, mischievous lid) lives in the `d*` delta
/// fields: the left eye is `base + delta`, the right eye is `base - delta` (see `left` / `right`).
struct ExpressionParams: Equatable, Sendable {
    /// Every lane, in storage order. `rawValue` is the lane index.
    enum Field: Int, CaseIterable, Sendable {
        // per eye (shared base)
        case eyeW, eyeH, corner, upperLid, lowerLid, lidTilt, browY, browAngle, pupil, gazeX, gazeY
        // left/right deltas (left = base + d, right = base - d)
        case dEyeH, dUpperLid, dLowerLid, dLidTilt, dBrowY, dBrowAngle, dPupil
        // global
        case blinkRate, blinkSpeed, squash, wobble, tremble, glow, tintR, tintG, tintB
        case mouthCurve, mouthOpen, mouthWidth, eyeSpacing
        // extras (intensities 0...1)
        case tears, blush, hearts, sweat, zzz, question, angerMark, sparkles

        static let count = 39

        var isExtra: Bool { rawValue >= Field.tears.rawValue }
        var range: ClosedRange<Float> { ExpressionParams.lo[self]...ExpressionParams.hi[self] }
        var neutral: Float { ExpressionParams.neutral[self] }
    }

    var v0 = SIMD8<Float>(repeating: 0)
    var v1 = SIMD8<Float>(repeating: 0)
    var v2 = SIMD8<Float>(repeating: 0)
    var v3 = SIMD8<Float>(repeating: 0)
    var v4 = SIMD8<Float>(repeating: 0)

    init() { self = ExpressionParams.neutral }

    private init(raw: Void) {}
    static func zero() -> ExpressionParams { ExpressionParams(raw: ()) }

    subscript(f: Field) -> Float {
        get {
            let i = f.rawValue
            switch i >> 3 {
            case 0: return v0[i & 7]
            case 1: return v1[i & 7]
            case 2: return v2[i & 7]
            case 3: return v3[i & 7]
            default: return v4[i & 7]
            }
        }
        set {
            let i = f.rawValue
            switch i >> 3 {
            case 0: v0[i & 7] = newValue
            case 1: v1[i & 7] = newValue
            case 2: v2[i & 7] = newValue
            case 3: v3[i & 7] = newValue
            default: v4[i & 7] = newValue
            }
        }
    }

    // MARK: named accessors
    var eyeW: Float { get { self[.eyeW] } set { self[.eyeW] = newValue } }
    var eyeH: Float { get { self[.eyeH] } set { self[.eyeH] = newValue } }
    var corner: Float { get { self[.corner] } set { self[.corner] = newValue } }
    var upperLid: Float { get { self[.upperLid] } set { self[.upperLid] = newValue } }
    var lowerLid: Float { get { self[.lowerLid] } set { self[.lowerLid] = newValue } }
    var lidTilt: Float { get { self[.lidTilt] } set { self[.lidTilt] = newValue } }
    var browY: Float { get { self[.browY] } set { self[.browY] = newValue } }
    var browAngle: Float { get { self[.browAngle] } set { self[.browAngle] = newValue } }
    var pupil: Float { get { self[.pupil] } set { self[.pupil] = newValue } }
    var gazeX: Float { get { self[.gazeX] } set { self[.gazeX] = newValue } }
    var gazeY: Float { get { self[.gazeY] } set { self[.gazeY] = newValue } }
    var dEyeH: Float { get { self[.dEyeH] } set { self[.dEyeH] = newValue } }
    var dUpperLid: Float { get { self[.dUpperLid] } set { self[.dUpperLid] = newValue } }
    var dLowerLid: Float { get { self[.dLowerLid] } set { self[.dLowerLid] = newValue } }
    var dLidTilt: Float { get { self[.dLidTilt] } set { self[.dLidTilt] = newValue } }
    var dBrowY: Float { get { self[.dBrowY] } set { self[.dBrowY] = newValue } }
    var dBrowAngle: Float { get { self[.dBrowAngle] } set { self[.dBrowAngle] = newValue } }
    var dPupil: Float { get { self[.dPupil] } set { self[.dPupil] = newValue } }
    var blinkRate: Float { get { self[.blinkRate] } set { self[.blinkRate] = newValue } }
    var blinkSpeed: Float { get { self[.blinkSpeed] } set { self[.blinkSpeed] = newValue } }
    var squash: Float { get { self[.squash] } set { self[.squash] = newValue } }
    var wobble: Float { get { self[.wobble] } set { self[.wobble] = newValue } }
    var tremble: Float { get { self[.tremble] } set { self[.tremble] = newValue } }
    var glow: Float { get { self[.glow] } set { self[.glow] = newValue } }
    var tintR: Float { get { self[.tintR] } set { self[.tintR] = newValue } }
    var tintG: Float { get { self[.tintG] } set { self[.tintG] = newValue } }
    var tintB: Float { get { self[.tintB] } set { self[.tintB] = newValue } }
    var mouthCurve: Float { get { self[.mouthCurve] } set { self[.mouthCurve] = newValue } }
    var mouthOpen: Float { get { self[.mouthOpen] } set { self[.mouthOpen] = newValue } }
    var mouthWidth: Float { get { self[.mouthWidth] } set { self[.mouthWidth] = newValue } }
    var eyeSpacing: Float { get { self[.eyeSpacing] } set { self[.eyeSpacing] = newValue } }
    var tears: Float { get { self[.tears] } set { self[.tears] = newValue } }
    var blush: Float { get { self[.blush] } set { self[.blush] = newValue } }
    var hearts: Float { get { self[.hearts] } set { self[.hearts] = newValue } }
    var sweat: Float { get { self[.sweat] } set { self[.sweat] = newValue } }
    var zzz: Float { get { self[.zzz] } set { self[.zzz] = newValue } }
    var question: Float { get { self[.question] } set { self[.question] = newValue } }
    var angerMark: Float { get { self[.angerMark] } set { self[.angerMark] = newValue } }
    var sparkles: Float { get { self[.sparkles] } set { self[.sparkles] = newValue } }

    // MARK: per-eye resolution
    /// One eye with the L/R delta applied. POD, computed on demand (no allocation).
    struct Eye: Equatable, Sendable {
        var eyeW, eyeH, corner, upperLid, lowerLid, lidTilt, browY, browAngle, pupil, gazeX, gazeY: Float
    }

    /// `sign` = +1 for the left eye, -1 for the right.
    func eye(sign: Float) -> Eye {
        Eye(eyeW: eyeW, eyeH: Self.clampField(.eyeH, eyeH + sign * dEyeH), corner: corner,
            upperLid: Self.clampField(.upperLid, upperLid + sign * dUpperLid),
            lowerLid: Self.clampField(.lowerLid, lowerLid + sign * dLowerLid),
            lidTilt: Self.clampField(.lidTilt, lidTilt + sign * dLidTilt),
            browY: Self.clampField(.browY, browY + sign * dBrowY),
            browAngle: Self.clampField(.browAngle, browAngle + sign * dBrowAngle),
            pupil: Self.clampField(.pupil, pupil + sign * dPupil), gazeX: gazeX, gazeY: gazeY)
    }
    var left: Eye { eye(sign: 1) }
    var right: Eye { eye(sign: -1) }

    private static func clampField(_ f: Field, _ x: Float) -> Float { min(max(x, lo[f]), hi[f]) }

    // MARK: valid ranges
    static let neutral: ExpressionParams = {
        var p = ExpressionParams.zero()
        p.eyeW = 1; p.eyeH = 1; p.corner = 0.5; p.pupil = 1
        p.blinkRate = 1; p.blinkSpeed = 1; p.glow = 0.6
        p.tintR = 1; p.tintG = 1; p.tintB = 1
        p.mouthWidth = 1; p.eyeSpacing = 1
        return p
    }()

    static let lo: ExpressionParams = {
        var p = ExpressionParams.zero()
        p.eyeW = 0.3; p.eyeH = 0.1; p.corner = 0; p.upperLid = 0; p.lowerLid = 0; p.lidTilt = -1
        p.browY = -1; p.browAngle = -1; p.pupil = 0.2; p.gazeX = -1; p.gazeY = -1
        p.dEyeH = -0.5; p.dUpperLid = -1; p.dLowerLid = -1; p.dLidTilt = -1; p.dBrowY = -1; p.dBrowAngle = -1; p.dPupil = -0.5
        p.blinkRate = 0; p.blinkSpeed = 0.3; p.squash = -0.5; p.wobble = 0; p.tremble = 0; p.glow = 0
        p.tintR = 0; p.tintG = 0; p.tintB = 0
        p.mouthCurve = -1; p.mouthOpen = 0; p.mouthWidth = 0.2; p.eyeSpacing = 0.6
        return p
    }()

    static let hi: ExpressionParams = {
        var p = ExpressionParams.zero()
        p.eyeW = 1.8; p.eyeH = 1.8; p.corner = 1; p.upperLid = 1; p.lowerLid = 1; p.lidTilt = 1
        p.browY = 1; p.browAngle = 1; p.pupil = 1.6; p.gazeX = 1; p.gazeY = 1
        p.dEyeH = 0.5; p.dUpperLid = 1; p.dLowerLid = 1; p.dLidTilt = 1; p.dBrowY = 1; p.dBrowAngle = 1; p.dPupil = 0.5
        p.blinkRate = 3; p.blinkSpeed = 3; p.squash = 0.5; p.wobble = 1; p.tremble = 1; p.glow = 1.5
        p.tintR = 1; p.tintG = 1; p.tintB = 1
        p.mouthCurve = 1; p.mouthOpen = 1; p.mouthWidth = 1.8; p.eyeSpacing = 1.4
        p.tears = 1; p.blush = 1; p.hearts = 1; p.sweat = 1; p.zzz = 1; p.question = 1; p.angerMark = 1; p.sparkles = 1
        return p
    }()

    /// Every field clamped to its valid range (lanes past `Field.count` are pinned to 0).
    func clamped() -> ExpressionParams {
        var r = self
        r.v0 = pointwiseMin(pointwiseMax(v0, Self.lo.v0), Self.hi.v0)
        r.v1 = pointwiseMin(pointwiseMax(v1, Self.lo.v1), Self.hi.v1)
        r.v2 = pointwiseMin(pointwiseMax(v2, Self.lo.v2), Self.hi.v2)
        r.v3 = pointwiseMin(pointwiseMax(v3, Self.lo.v3), Self.hi.v3)
        r.v4 = pointwiseMin(pointwiseMax(v4, Self.lo.v4), Self.hi.v4)
        return r
    }

    /// True when every field is finite and within range.
    var isValid: Bool {
        for f in Field.allCases { let x = self[f]; if !x.isFinite || x < Self.lo[f] || x > Self.hi[f] { return false } }
        return true
    }

    /// Largest absolute per-field difference (used by tests and settle detection).
    func maxAbsDifference(_ o: ExpressionParams) -> Float {
        var m: Float = 0
        for f in Field.allCases { m = max(m, abs(self[f] - o[f])) }
        return m
    }
}
