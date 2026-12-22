import SwiftUI

/// A grid with a fixed number of equal columns, filled row by row. Unlike `LazyVGrid` every cell is always in
/// the view tree, and changing `columns` only moves the cells (portrait and landscape use different counts).
struct ColumnGrid: Layout {
    var columns: Int
    var spacing: CGFloat = 8

    private func cellWidth(_ width: CGFloat) -> CGFloat {
        max((width - spacing * CGFloat(columns - 1)) / CGFloat(columns), 0)
    }

    /// Height of each row: its tallest cell at the column width.
    private func rowHeights(_ subviews: Subviews, cell: CGFloat) -> [CGFloat] {
        stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews[start..<min(start + columns, subviews.count)]
                .map { $0.sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }.max() ?? 0
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let rows = rowHeights(subviews, cell: cellWidth(width))
        return CGSize(width: width, height: rows.reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cell = cellWidth(bounds.width)
        let rows = rowHeights(subviews, cell: cell)
        var y = bounds.minY
        for (r, height) in rows.enumerated() {
            for c in 0..<columns where r * columns + c < subviews.count {
                subviews[r * columns + c].place(
                    at: CGPoint(x: bounds.minX + CGFloat(c) * (cell + spacing), y: y),
                    proposal: ProposedViewSize(width: cell, height: height))
            }
            y += height + spacing
        }
    }
}
