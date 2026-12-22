import SwiftUI

/// F05: the face's extras (tears, blush, hearts, sparkles, sweat, Zzz, question mark, anger mark).
/// Each extra's strength is its `ExpressionParams` lane (0...1, springs in and out with the mood). Particle
/// motion is a pure function of the frame clock (`phase`), over FIXED slot counts, so nothing is allocated or
/// recycled at runtime: a slot is "recycled" when its phase wraps from 1 back to 0. Shapes are unit paths built
/// once and drawn through a translated/scaled copy of the context.
enum FaceExtras {
    typealias Field = ExpressionParams.Field

    /// Fixed particle capacity per extra (both eyes counted for tears).
    static func capacity(_ f: Field) -> Int {
        switch f {
        case .tears: return 6
        case .hearts: return 6
        case .zzz: return 4
        case .sweat: return 2
        case .sparkles: return 6
        case .blush, .question, .angerMark: return 1
        default: return 0
        }
    }

    /// How many slots are live at an intensity: never more than `capacity`, none when the extra is off.
    static func liveSlots(_ f: Field, intensity: Float) -> Int {
        guard f.isExtra, intensity > 0.02 else { return 0 }
        return min(max(Int((intensity * Float(capacity(f))).rounded(.up)), 1), capacity(f))
    }

    /// Looping phase 0..<1 of `slot` out of `count` evenly staggered slots.
    @inline(__always) static func phase(slot: Int, count: Int, speed: Double, now: Double) -> CGFloat {
        let x = now * speed + Double(slot) / Double(max(count, 1))
        return CGFloat(x - x.rounded(.down))
    }

    /// Fade in over the first 15% of the loop, out over the last 35%.
    @inline(__always) static func envelope(_ u: CGFloat) -> CGFloat { min(u / 0.15, 1) * min((1 - u) / 0.35, 1) }

    /// Where an extra paints, for pixel checks (canvas points).
    static func region(_ f: Field, in size: CGSize) -> CGRect {
        let l = FaceLayout(size), W = l.W, cy = l.cy
        return unit(f, W: W, cy: cy).offsetBy(dx: l.x0, dy: 0)
    }

    private static func unit(_ f: Field, W: CGFloat, cy: CGFloat) -> CGRect {
        switch f {
        case .tears: return CGRect(x: W * 0.05, y: cy + W * 0.15, width: W * 0.90, height: W * 0.38)
        case .blush: return CGRect(x: W * 0.05, y: cy + W * 0.12, width: W * 0.90, height: W * 0.24)
        case .hearts: return CGRect(x: W * 0.15, y: cy - W * 0.50, width: W * 0.70, height: W * 0.75)
        case .sweat: return CGRect(x: W * 0.74, y: cy - W * 0.30, width: W * 0.26, height: W * 0.50)
        case .zzz: return CGRect(x: W * 0.62, y: cy - W * 0.62, width: W * 0.38, height: W * 0.55)
        case .question: return CGRect(x: W * 0.66, y: cy - W * 0.56, width: W * 0.30, height: W * 0.36)
        case .angerMark: return CGRect(x: W * 0.62, y: cy - W * 0.55, width: W * 0.34, height: W * 0.36)
        case .sparkles: return CGRect(x: 0, y: cy - W * 0.45, width: W, height: W * 0.75)
        default: return .zero
        }
    }

    // MARK: unit shapes (built once)
    static let heart: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0.5))
        p.addCurve(to: CGPoint(x: -0.5, y: -0.15), control1: CGPoint(x: -0.15, y: 0.35), control2: CGPoint(x: -0.5, y: 0.15))
        p.addCurve(to: CGPoint(x: 0, y: -0.15), control1: CGPoint(x: -0.5, y: -0.5), control2: CGPoint(x: -0.05, y: -0.5))
        p.addCurve(to: CGPoint(x: 0.5, y: -0.15), control1: CGPoint(x: 0.05, y: -0.5), control2: CGPoint(x: 0.5, y: -0.5))
        p.addCurve(to: CGPoint(x: 0, y: 0.5), control1: CGPoint(x: 0.5, y: 0.15), control2: CGPoint(x: 0.15, y: 0.35))
        p.closeSubpath()
        return p
    }()
    static let drop: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: -0.6))
        p.addCurve(to: CGPoint(x: 0, y: 0.5), control1: CGPoint(x: 0.1, y: -0.2), control2: CGPoint(x: 0.55, y: 0.1))
        p.addCurve(to: CGPoint(x: 0, y: -0.6), control1: CGPoint(x: -0.55, y: 0.1), control2: CGPoint(x: -0.1, y: -0.2))
        p.closeSubpath()
        return p
    }()
    static let star: Path = {
        var p = Path()
        let pts: [(CGFloat, CGFloat)] = [(0, -1), (0.22, -0.22), (1, 0), (0.22, 0.22), (0, 1), (-0.22, 0.22), (-1, 0), (-0.22, -0.22)]
        p.move(to: CGPoint(x: pts[0].0, y: pts[0].1))
        for q in pts.dropFirst() { p.addLine(to: CGPoint(x: q.0, y: q.1)) }
        p.closeSubpath()
        return p
    }()
    static let zee: Path = {
        var p = Path()
        p.move(to: CGPoint(x: -0.5, y: -0.5)); p.addLine(to: CGPoint(x: 0.5, y: -0.5))
        p.addLine(to: CGPoint(x: -0.5, y: 0.5)); p.addLine(to: CGPoint(x: 0.5, y: 0.5))
        return p
    }()
    static let questionHook: Path = {
        var p = Path()
        p.move(to: CGPoint(x: -0.3, y: -0.3))
        p.addCurve(to: CGPoint(x: 0, y: -0.62), control1: CGPoint(x: -0.3, y: -0.5), control2: CGPoint(x: -0.15, y: -0.62))
        p.addCurve(to: CGPoint(x: 0.3, y: -0.3), control1: CGPoint(x: 0.15, y: -0.62), control2: CGPoint(x: 0.3, y: -0.5))
        p.addCurve(to: CGPoint(x: 0, y: 0.05), control1: CGPoint(x: 0.3, y: -0.12), control2: CGPoint(x: 0, y: -0.1))
        p.addLine(to: CGPoint(x: 0, y: 0.18))
        return p
    }()
    static let questionDot: Path = {
        var p = Path()
        p.addEllipse(in: CGRect(x: -0.08, y: 0.38, width: 0.16, height: 0.16))
        return p
    }()
    static let anger: Path = {
        var p = Path()
        for (sx, sy) in [(1.0, 1.0), (-1.0, 1.0), (1.0, -1.0), (-1.0, -1.0)] as [(CGFloat, CGFloat)] {
            p.move(to: CGPoint(x: sx * 0.12, y: sy * 1.0))
            p.addQuadCurve(to: CGPoint(x: sx * 1.0, y: sy * 0.12), control: CGPoint(x: sx * 0.3, y: sy * 0.3))
        }
        return p
    }()
    static let ellipse: Path = {
        var p = Path()
        p.addEllipse(in: CGRect(x: -0.5, y: -0.5, width: 1, height: 1))
        return p
    }()

    private static let tearColor = Color(.sRGB, red: 0.55, green: 0.82, blue: 1.0, opacity: 1)
    private static let blushColor = Color(.sRGB, red: 1.0, green: 0.38, blue: 0.5, opacity: 1)
    private static let heartColor = Color(.sRGB, red: 1.0, green: 0.30, blue: 0.5, opacity: 1)
    private static let angerColor = Color(.sRGB, red: 1.0, green: 0.22, blue: 0.16, opacity: 1)
    private static let sparkleColor = Color(.sRGB, red: 1.0, green: 0.95, blue: 0.7, opacity: 1)
    private static let sparkleSpots: [(x: CGFloat, y: CGFloat, speed: Double)] = [
        (0.08, -0.30, 0.9), (0.90, -0.26, 1.1), (0.50, -0.30, 0.8), (0.04, 0.08, 1.0), (0.96, 0.06, 0.85), (0.50, 0.08, 1.2),
    ]

    private static let zStyle = StrokeStyle(lineWidth: 0.2, lineCap: .round, lineJoin: .round)
    private static let questionStyle = StrokeStyle(lineWidth: 0.12, lineCap: .round, lineJoin: .round)
    private static let angerStyle = StrokeStyle(lineWidth: 0.26, lineCap: .round)

    /// Fills a unit path through `m` at `alpha`. Uses the context's own transform and opacity (restored after) instead of
    /// a copied context and a per-draw `Color.opacity(_:)` box, so a draw allocates nothing of its own.
    @inline(__always) private static func fill(_ ctx: inout GraphicsContext, _ path: Path, _ m: CGAffineTransform, _ color: Color, _ alpha: Double) {
        let t = ctx.transform, o = ctx.opacity
        ctx.transform = m.concatenating(t); ctx.opacity = o * alpha
        ctx.fill(path, with: .color(color))
        ctx.transform = t; ctx.opacity = o
    }
    @inline(__always) private static func stroke(_ ctx: inout GraphicsContext, _ path: Path, _ m: CGAffineTransform, _ color: Color, _ alpha: Double, _ style: StrokeStyle) {
        let t = ctx.transform, o = ctx.opacity
        ctx.transform = m.concatenating(t); ctx.opacity = o * alpha
        ctx.stroke(path, with: .color(color), style: style)
        ctx.transform = t; ctx.opacity = o
    }
    @inline(__always) private static func xf(_ x: CGFloat, _ y: CGFloat, _ sx: CGFloat, _ sy: CGFloat) -> CGAffineTransform {
        CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: x, ty: y)
    }

    /// Draws every extra with intensity > 0. Everything is skipped when all lanes are 0. Allocation-free per frame.
    /// The context is already translated to the face column (`layout.x0`).
    static func draw(_ ctx: inout GraphicsContext, layout: FaceLayout, p: ExpressionParams, base: Color, now: Double) {
        let W = layout.W, cy = layout.cy
        let eyeDX = W * FaceShapes.eyeOffsetX * CGFloat(p.eyeSpacing)
        let eyeBottom = cy + W * FaceShapes.eyeBaseH * CGFloat(p.eyeH) / 2

        if p.blush > 0.02 {
            let a = Double(p.blush) * (0.85 + 0.15 * sin(now * 2.2))
            var s: CGFloat = -1
            while s <= 1 {
                var k = 0
                while k < 3 {
                    let grow: CGFloat = k == 0 ? 1.0 : (k == 1 ? 0.72 : 0.45)
                    fill(&ctx, ellipse, xf(W / 2 + s * eyeDX, eyeBottom + W * 0.07, W * 0.24 * grow, W * 0.12 * grow), blushColor, a * (0.16 + 0.1 * Double(k)))
                    k += 1
                }
                s += 2
            }
        }

        let nTear = liveSlots(.tears, intensity: p.tears)
        if nTear > 0 {
            let cap = capacity(.tears)
            for slot in 0..<nTear {
                let side: CGFloat = slot % 2 == 0 ? -1 : 1
                let u = phase(slot: slot / 2, count: cap / 2, speed: 0.45, now: now + Double(slot % 2) * 0.17)
                let x = W / 2 + side * (eyeDX + W * 0.04)
                let y = eyeBottom - W * 0.02 + u * W * 0.34
                let r = W * 0.036
                fill(&ctx, drop, xf(x, y, r, r * 1.5), tearColor, Double(envelope(u) * min(CGFloat(p.tears) * 1.5, 1)))
            }
        }

        let nHeart = liveSlots(.hearts, intensity: p.hearts)
        if nHeart > 0 {
            let cap = capacity(.hearts)
            for slot in 0..<nHeart {
                let u = phase(slot: slot, count: cap, speed: 0.22, now: now)
                let lane = CGFloat((slot * 5) % cap) / CGFloat(cap - 1) - 0.5
                let x = W / 2 + lane * W * 0.55 + CGFloat(sin(now * 1.6 + Double(slot) * 1.3)) * W * 0.02
                let y = cy + W * 0.15 - u * W * 0.62
                let s = W * (0.05 + 0.05 * (0.5 + 0.5 * CGFloat(sin(Double(slot) * 2.1)))) * (0.6 + 0.6 * u)
                fill(&ctx, heart, xf(x, y, s, s), heartColor, Double(envelope(u)))
            }
        }

        let nSweat = liveSlots(.sweat, intensity: p.sweat)
        if nSweat > 0 {
            for slot in 0..<nSweat {
                let u = phase(slot: slot, count: 2, speed: 0.3, now: now)
                let x = W / 2 + eyeDX + W * 0.19 + CGFloat(slot) * W * 0.03
                let y = cy - W * 0.22 + u * W * 0.34
                let r = W * 0.045
                fill(&ctx, drop, xf(x, y, r, r * 1.5), tearColor, Double(envelope(u) * min(CGFloat(p.sweat) * 1.6, 1)))
            }
        }

        let nZ = liveSlots(.zzz, intensity: p.zzz)
        if nZ > 0 {
            for slot in 0..<nZ {
                let u = phase(slot: slot, count: capacity(.zzz), speed: 0.16, now: now)
                let x = W * 0.70 + u * W * 0.14 + CGFloat(sin(now * 1.3 + Double(slot))) * W * 0.012
                let y = cy - W * 0.14 - u * W * 0.40
                let s = W * (0.03 + 0.06 * u)
                stroke(&ctx, zee, xf(x, y, s, s), base, Double(envelope(u)), zStyle)
            }
        }

        if p.question > 0.02 {
            let bob = CGFloat(sin(now * 3.0)) * W * 0.018
            let s = W * 0.16 * (0.5 + 0.5 * CGFloat(min(p.question, 1)))
            let ang = (8 + 4 * sin(now * 2.0)) * Double.pi / 180
            let m = CGAffineTransform(a: s * CGFloat(cos(ang)), b: s * CGFloat(sin(ang)), c: -s * CGFloat(sin(ang)), d: s * CGFloat(cos(ang)),
                                      tx: W * 0.80, ty: cy - W * 0.36 + bob)
            let a = Double(min(p.question * 1.4, 1))
            stroke(&ctx, questionHook, m, base, a, questionStyle)
            fill(&ctx, questionDot, m, base, a)
        }

        if p.angerMark > 0.02 {
            let pulse = 1 + 0.14 * CGFloat(sin(now * 7.0))
            let s = W * 0.085 * pulse * (0.6 + 0.4 * CGFloat(min(p.angerMark, 1)))
            stroke(&ctx, anger, xf(W * 0.78, cy - W * 0.40, s, s), angerColor, Double(min(p.angerMark * 1.4, 1)), angerStyle)
        }

        let nSpark = liveSlots(.sparkles, intensity: p.sparkles)
        if nSpark > 0 {
            for slot in 0..<nSpark {
                let sp = sparkleSpots[slot]
                let u = phase(slot: slot, count: capacity(.sparkles), speed: sp.speed * 0.6, now: now)
                let tw = max(sin(.pi * u), 0)
                let s = W * 0.05 * (0.4 + 0.8 * tw) * (0.7 + 0.3 * CGFloat(min(p.sparkles, 1)))
                let ang = Double(u) * .pi / 2
                let m = CGAffineTransform(a: s * CGFloat(cos(ang)), b: s * CGFloat(sin(ang)), c: -s * CGFloat(sin(ang)), d: s * CGFloat(cos(ang)),
                                          tx: W * sp.x, ty: cy + W * sp.y)
                fill(&ctx, star, m, sparkleColor, Double(tw * tw))
            }
        }
    }
}
