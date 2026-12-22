import SwiftUI

/// F08: `.harnessFrame(id)` reports where a view really is on screen (window coordinates) to the harness
/// `ui_frames` command, so layout checks measure the layout instead of recomputing it. DEBUG only; in other
/// builds the view is returned unchanged.
extension View {
    @ViewBuilder func harnessFrame(_ id: String) -> some View {
        #if DEBUG
        background(GeometryReader { g in
            let frame = g.frame(in: .global)
            Color.clear
                .onAppear { HarnessFrames.shared.frames[id] = frame }
                .onChange(of: frame) { _, f in HarnessFrames.shared.frames[id] = f }
                .onDisappear { HarnessFrames.shared.frames[id] = nil }
        })
        #else
        self
        #endif
    }
}

#if DEBUG
/// Frames of the tagged views that are on screen now (set on appear and on change, removed on disappear).
@MainActor
final class HarnessFrames {
    static let shared = HarnessFrames()
    var frames: [String: CGRect] = [:]

    var json: [String: [CGFloat]] {
        frames.mapValues { [$0.minX, $0.minY, $0.width, $0.height] }
    }
}
#endif
