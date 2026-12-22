import SwiftUI

/// Path storage for the face renderer (F04), kept in one reference object so a frame reuses the same slots.
final class FaceScratch {
    var bg = Path()
    var eye = Path()
    var glow = Path()
    var lid = Path()
    var pupil = Path()
    var brow = Path()
    var mouth = Path()
}

/// Draws one face frame from `ExpressionParams` in a unit layout scaled to the face column's width `W` (`FaceLayout`), on black.
/// Eyes are glowing rounded rects (glow = layered fills of decreasing alpha, no live blur), lids are black quads
/// clipped to the eye, brows are stroked lines, the mouth is a stroked or filled quad curve.
enum FaceShapes {
    // Layout (fractions of the face column's width W; vertical centre of the eyes is a fraction of H on a tall canvas).
    static let eyeBaseW: CGFloat = 0.25
    static let eyeBaseH: CGFloat = 0.33
    static let eyeOffsetX: CGFloat = 0.235
    static let eyeCenterY: CGFloat = 0.44
    static let mouthDropY: CGFloat = 0.38

    /// Eye centre line in canvas points (used by snapshot analysis as well).
    static func eyeRegion(in size: CGSize) -> CGRect {
        let l = FaceLayout(size), w = l.W
        return CGRect(x: l.x0 + w * 0.10, y: l.cy - w * 0.20, width: w * 0.80, height: w * 0.40)
    }

    /// Outer edge of the wider eye, as a fraction of `W` from the face's centre line. Mirrors `w` and `cx` in `draw`:
    /// keep the two in step.
    static func eyeEdge(_ p: ExpressionParams) -> CGFloat {
        let sx = 1 + CGFloat(p.squash)
        let widest = CGFloat(max(p.eye(sign: 1).eyeW, p.eye(sign: -1).eyeW))
        return eyeOffsetX * CGFloat(p.eyeSpacing) + eyeBaseW * widest * sx / 2
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, p: ExpressionParams, accent: (r: Float, g: Float, b: Float),
                     now: Double, scratch: FaceScratch, glow quality: GlowQuality = .full) {
        let layout = FaceLayout(size)
        let W = layout.W
        scratch.bg = Path()
        scratch.bg.addRect(CGRect(origin: .zero, size: size))
        ctx.fill(scratch.bg, with: .color(.black))

        // Mood tint replaces the accent hue in proportion to how far it is from white (neutral keeps the accent).
        let d = min(max(1 - min(p.tintR, p.tintG, p.tintB), 0) * 1.6, 1)
        let r = accent.r + (p.tintR - accent.r) * d, g = accent.g + (p.tintG - accent.g) * d, b = accent.b + (p.tintB - accent.b) * d
        let base = Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: 1)
        let core = Color(.sRGB, red: Double(r + (1 - r) * 0.7), green: Double(g + (1 - g) * 0.7), blue: Double(b + (1 - b) * 0.7), opacity: 0.9)

        // Everything below is in face-column coordinates: x runs 0...W from the column's left edge.
        ctx.translateBy(x: layout.x0, y: 0)
        let cy = layout.cy
        let t = Float(now)
        let shakeX = CGFloat(sinf(t * 53) * p.tremble) * W * 0.005
        let sx = 1 + CGFloat(p.squash), sy = 1 - CGFloat(p.squash)
        let glowR = W * 0.075 * CGFloat(p.glow)

        for side in 0..<2 {
            let sign: Float = side == 0 ? 1 : -1
            let e = p.eye(sign: sign)
            let w = W * eyeBaseW * CGFloat(e.eyeW) * sx
            let h = W * eyeBaseH * CGFloat(e.eyeH) * sy
            let cx = W / 2 + (side == 0 ? -1 : 1) * W * eyeOffsetX * CGFloat(p.eyeSpacing) + shakeX
            let bob = CGFloat(sinf(t * 6.5 + Float(side) * 2.1) * p.wobble) * W * 0.012
            let rect = CGRect(x: cx - w / 2, y: cy - h / 2 + bob, width: w, height: h)
            let radius = min(w, h) / 2 * (0.3 + 0.7 * CGFloat(e.corner))

            // Lid coverage is capped so a closed eye stays a thin glowing line.
            var up = CGFloat(e.upperLid), low = CGFloat(e.lowerLid)
            let cover = up + low
            if cover > 0.94 { up *= 0.94 / cover; low *= 0.94 / cover }
            let visTop = rect.minY + up * h, visBottom = rect.maxY - low * h

            // Glow: layered rounded rects of decreasing alpha around the visible part of the eye.
            if visBottom - visTop > 1, p.glow > 0.01, quality != .off {
                // X04: full = 3 layers, simplified = 1 layer (thermal fair/serious), off = none (critical).
                for i in 1...(quality == .full ? 3 : 1) {
                    let grow = glowR * CGFloat(i) / (quality == .full ? 3 : 2)
                    let a = 0.26 * Double(min(p.glow, 1.2)) / Double(i)
                    scratch.glow = Path()
                    scratch.glow.addRoundedRect(in: CGRect(x: rect.minX - grow, y: visTop - grow, width: w + 2 * grow, height: visBottom - visTop + 2 * grow),
                                                cornerSize: CGSize(width: radius + grow, height: radius + grow))
                    ctx.fill(scratch.glow, with: .color(base.opacity(a)))
                }
            }

            scratch.eye = Path()
            scratch.eye.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
            ctx.fill(scratch.eye, with: .color(base))

            ctx.drawLayer { l in
                l.clip(to: scratch.eye)
                // Pupil: a bright core that follows the gaze.
                let pr = min(w, h) * 0.22 * CGFloat(e.pupil)
                let px = rect.midX + CGFloat(e.gazeX) * (w / 2 - pr) * 0.8
                let py = rect.midY + CGFloat(e.gazeY) * (h / 2 - pr) * 0.8
                scratch.pupil = Path()
                scratch.pupil.addEllipse(in: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2))
                l.fill(scratch.pupil, with: .color(core))

                // Upper lid quad (tilt: > 0 lowers the inner side, < 0 the outer side).
                let tilt = CGFloat(e.lidTilt)
                let yOuter = visTop - tilt * h * 0.25
                let yInner = visTop + tilt * h * 0.35
                let leftIsOuter = sign > 0
                let pad = w * 0.2
                scratch.lid = Path()
                scratch.lid.move(to: CGPoint(x: rect.minX - pad, y: rect.minY - pad))
                scratch.lid.addLine(to: CGPoint(x: rect.maxX + pad, y: rect.minY - pad))
                scratch.lid.addLine(to: CGPoint(x: rect.maxX + pad, y: leftIsOuter ? yInner : yOuter))
                scratch.lid.addLine(to: CGPoint(x: rect.minX - pad, y: leftIsOuter ? yOuter : yInner))
                scratch.lid.closeSubpath()
                l.fill(scratch.lid, with: .color(.black))
                // Lower lid.
                scratch.lid = Path()
                scratch.lid.addRect(CGRect(x: rect.minX - pad, y: visBottom, width: w + 2 * pad, height: h))
                l.fill(scratch.lid, with: .color(.black))
            }

            // Brow: line over the eye; alpha follows how far the brow is from rest so it fades in smoothly.
            let dev = abs(e.browY) + abs(e.browAngle)
            let ba = min(Double(dev) * 3, 0.9)
            if ba > 0.02 {
                let outerX = side == 0 ? rect.minX + w * 0.05 : rect.maxX - w * 0.05
                let innerX = side == 0 ? rect.maxX - w * 0.05 : rect.minX + w * 0.05
                let by = rect.minY - W * 0.045 - CGFloat(e.browY) * W * 0.09
                let tiltY = CGFloat(e.browAngle) * W * 0.05
                scratch.brow = Path()
                scratch.brow.move(to: CGPoint(x: outerX, y: by - tiltY))
                scratch.brow.addLine(to: CGPoint(x: innerX, y: by + tiltY))
                ctx.stroke(scratch.brow, with: .color(base.opacity(ba)), style: StrokeStyle(lineWidth: W * 0.014, lineCap: .round))
            }
        }

        // Mouth: a curve that smiles (curve > 0) or frowns, opening into a filled shape.
        let mx = W / 2 + shakeX, my = cy + W * mouthDropY
        let mw = W * 0.2 * CGFloat(p.mouthWidth)
        let curve = CGFloat(p.mouthCurve) * W * 0.06
        let open = CGFloat(p.mouthOpen) * W * 0.12
        scratch.mouth = Path()
        scratch.mouth.move(to: CGPoint(x: mx - mw / 2, y: my))
        scratch.mouth.addQuadCurve(to: CGPoint(x: mx + mw / 2, y: my), control: CGPoint(x: mx, y: my + curve * 2 - open * 0.35))
        if open > W * 0.004 {
            scratch.mouth.addQuadCurve(to: CGPoint(x: mx - mw / 2, y: my), control: CGPoint(x: mx, y: my + curve * 2 + open * 1.7))
            ctx.fill(scratch.mouth, with: .color(base.opacity(0.9)))
        } else {
            ctx.stroke(scratch.mouth, with: .color(base.opacity(0.14)), style: StrokeStyle(lineWidth: W * 0.03, lineCap: .round))
            ctx.stroke(scratch.mouth, with: .color(base), style: StrokeStyle(lineWidth: W * 0.012, lineCap: .round))
        }

        FaceExtras.draw(&ctx, layout: layout, p: p, base: base, now: now)
        ctx.translateBy(x: -layout.x0, y: 0)
    }

}
