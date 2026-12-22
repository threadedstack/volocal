import CoreGraphics

/// Where the face sits in a canvas of any shape (F08). The face is drawn in a column `W` wide whose left edge is
/// `x0`, with the eye line at `cy`. A tall canvas (the phone in portrait, the gallery tiles) uses its full width;
/// a wide one (landscape) is limited by its height, and the column is centred with black on either side.
struct FaceLayout {
    /// Canvas height the face needs per unit of width: 0.62 W above the eye line (the Zzz) and 0.58 W below (tears).
    static let above: CGFloat = 0.62
    static let below: CGFloat = 0.58
    /// The eyes of every mood stay within this fraction of `W` either side of the centre.
    static let eyeHalfSpan: CGFloat = 0.42

    let W: CGFloat
    let x0: CGFloat
    let cy: CGFloat

    init(_ size: CGSize) {
        let w = min(size.width, size.height / (Self.above + Self.below))
        W = w
        x0 = (size.width - w) / 2
        cy = min(max(size.height * FaceShapes.eyeCenterY, Self.above * w), size.height - Self.below * w)
    }

    /// Free width beside the eyes on one side of a canvas (landscape side panels), inside that side's safe-area inset.
    static func sideWidth(canvas: CGSize, inset: CGFloat) -> CGFloat {
        max(canvas.width / 2 - eyeHalfSpan * FaceLayout(canvas).W - inset - 8, 0)
    }
}
