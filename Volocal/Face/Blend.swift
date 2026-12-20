import Foundation

/// F01 blending math: pure value operations on `ExpressionParams`. No allocation, no shared state.
extension ExpressionParams {
    // Raw lane arithmetic (unclamped); the public ops below clamp.
    static func + (a: ExpressionParams, b: ExpressionParams) -> ExpressionParams {
        var r = a; r.v0 += b.v0; r.v1 += b.v1; r.v2 += b.v2; r.v3 += b.v3; r.v4 += b.v4; return r
    }
    static func - (a: ExpressionParams, b: ExpressionParams) -> ExpressionParams {
        var r = a; r.v0 -= b.v0; r.v1 -= b.v1; r.v2 -= b.v2; r.v3 -= b.v3; r.v4 -= b.v4; return r
    }
    static func * (a: ExpressionParams, k: Float) -> ExpressionParams {
        var r = a; r.v0 *= k; r.v1 *= k; r.v2 *= k; r.v3 *= k; r.v4 *= k; return r
    }

    /// Linear interpolation, `t` clamped to 0...1. Exact at both endpoints.
    static func lerp(_ a: ExpressionParams, _ b: ExpressionParams, _ t: Float) -> ExpressionParams {
        let u = min(max(t, 0), 1), w = 1 - u
        var r = a
        r.v0 = a.v0 * w + b.v0 * u; r.v1 = a.v1 * w + b.v1 * u; r.v2 = a.v2 * w + b.v2 * u
        r.v3 = a.v3 * w + b.v3 * u; r.v4 = a.v4 * w + b.v4 * u
        return r
    }

    /// Mood intensity 1/2/3 -> 0.55/1.0/1.45 (values outside 1...3 are clamped).
    static func intensityFactor(_ intensity: Int) -> Float {
        switch min(max(intensity, 1), 3) { case 1: return 0.55; case 3: return 1.45; default: return 1.0 }
    }

    /// Scales the deviation from neutral by `factor`, then clamps to the valid ranges.
    func scaled(byFactor factor: Float) -> ExpressionParams {
        let n = Self.neutral
        return (n + (self - n) * factor).clamped()
    }

    /// Scales the deviation from neutral by the intensity factor (1/2/3 -> 0.55/1.0/1.45), clamped.
    func scaled(by intensity: Int) -> ExpressionParams { scaled(byFactor: Self.intensityFactor(intensity)) }

    /// Layering mood -> phase -> reaction. `phase` and `reaction` are poses read as deviations from neutral and
    /// added on top of `base` with their weights; the result is clamped. Weight 0 leaves `base` unchanged.
    static func layered(base: ExpressionParams, phase: ExpressionParams, reaction: ExpressionParams,
                        phaseWeight: Float = 1, reactionWeight: Float = 1) -> ExpressionParams {
        let n = neutral
        return (base + (phase - n) * phaseWeight + (reaction - n) * reactionWeight).clamped()
    }
}

/// Critically damped spring over every field at once. Integrated analytically, so it is unconditionally stable
/// for any `dt` (frame-time jitter 8-33 ms and beyond). `settleMs` is the time to reach within 2% of a step.
struct ExpressionSpring: Sendable {
    static let minSettleMs: Float = 150
    static let maxSettleMs: Float = 400
    /// Critically damped: 1 - (1 + x) e^-x = 0.98 at x ~= 5.83.
    private static let settleK: Float = 5.83

    private(set) var omega: Float
    private(set) var velocity = ExpressionParams.zero()

    /// `settleMs` is clamped to 150...400.
    init(settleMs: Float) {
        omega = Self.settleK / (min(max(settleMs, Self.minSettleMs), Self.maxSettleMs) / 1000)
    }

    mutating func setSettle(ms: Float) {
        omega = Self.settleK / (min(max(ms, Self.minSettleMs), Self.maxSettleMs) / 1000)
    }

    mutating func reset() { velocity = ExpressionParams.zero() }

    /// Advances `p` toward `target` by `dt` seconds (`dt` clamped to 0...0.25), in place.
    mutating func step(_ p: inout ExpressionParams, target: ExpressionParams, dt: Float) {
        let h = min(max(dt, 0), 0.25)
        if h == 0 { return }
        let w = omega, e = expf(-w * h)
        let x = p - target, v = velocity
        let j = v + x * w                       // v + w x
        let nx = (x + j * h) * e
        let nv = (v - j * (w * h)) * e
        p = (target + nx).clamped()
        velocity = nv
    }
}
