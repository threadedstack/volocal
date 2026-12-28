import SwiftUI

/// F04: the robot face. A `TimelineView` (60 fps) drives one `Canvas` on black; each frame advances the
/// `FaceController` (F03's controller replaces it) and draws `ExpressionParams` through `FaceShapes`. It reads no
/// pipeline text and publishes nothing per frame.
struct RobotFaceView: View {
    let holder: FaceController
    /// Reference-type drawing state, created once with the view's identity.
    @State private var scratch = FaceScratch()
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    private static var debugPaused: Bool { FaceDebugPause.shared.paused }
    #else
    private static var debugPaused: Bool { false }
    #endif

    private static let refreshSlack: TimeInterval = 0.004

    var body: some View {
        // A display refresh can arrive a hair earlier than the nominal period; with the interval set to exactly one
        // period that refresh is skipped and the frame lasts two. The slack keeps every refresh of the target rate.
        TimelineView(.animation(minimumInterval: 1.0 / 60 - Self.refreshSlack, paused: scenePhase != .active || Self.debugPaused)) { timeline in
            Canvas(opaque: true, rendersAsynchronously: false) { ctx, size in
                #if DEBUG
                FaceFrameStats.shared.begin()
                defer { FaceFrameStats.shared.end() }
                if FaceFrameStats.shared.emptyCanvas { return }
                #endif
                let now = holder.drawClock(timeline.date.timeIntervalSinceReferenceDate)
                let p = holder.tick(now: now)
                FaceShapes.draw(&ctx, size: size, p: p, accent: holder.accent, now: now, scratch: scratch)
            }
        }
        .background(Color.black)
        .accessibilityIdentifier("face.canvas")
    }
}

#if DEBUG
import Observation

/// Harness-only: stops the face's `TimelineView` schedule (no frames at all), for GPU-contention measurements.
@MainActor @Observable final class FaceDebugPause {
    static let shared = FaceDebugPause()
    var paused = false
}
#endif

#if DEBUG
import Darwin
import QuartzCore

/// Counts Canvas closure invocations (not display-link ticks) and, optionally, the heap allocations made inside
/// the closure on the main thread. Frame timestamps go in a preallocated buffer.
final class FaceFrameStats: @unchecked Sendable {
    static let shared = FaceFrameStats()
    static let capacity = 1 << 15

    /// While true the closure draws nothing: the allocation baseline (an empty Canvas).
    nonisolated(unsafe) var emptyCanvas = false
    private let stamps = UnsafeMutablePointer<Double>.allocate(capacity: FaceFrameStats.capacity)
    private(set) var count = 0
    private let lock = NSLock()

    func begin() {
        VLAllocScopeBegin()
        let t = CACurrentMediaTime()
        if count < Self.capacity { stamps[count] = t; count += 1 }
    }
    func end() { VLAllocScopeEnd() }

    func reset() { lock.lock(); count = 0; lock.unlock(); VLAllocCountReset() }

    /// Timestamps (seconds) of the frames recorded since `reset()`.
    func timestamps() -> [Double] { Array(UnsafeBufferPointer(start: stamps, count: count)) }

    struct Window {
        var frames = 0
        var seconds = 0.0
        var renderHz = 0.0
        var p95FrameMs = 0.0
        var maxFrameMs = 0.0
        var droppedPct = 0.0
        var json: [String: Any] {
            ["frames": frames, "seconds": seconds, "renderHz": renderHz, "p95FrameMs": p95FrameMs,
             "maxFrameMs": maxFrameMs, "droppedPct": droppedPct]
        }
    }

    /// Render statistics over frames whose timestamp is in `[from, to)`. A frame is "dropped" when it arrived
    /// more than 25 ms (1.5 slots at 60 Hz) after the previous one.
    static func window(_ ts: [Double], from: Double, to: Double) -> Window {
        let f = ts.filter { $0 >= from && $0 < to }
        var w = Window()
        w.frames = f.count
        w.seconds = to - from
        guard f.count > 1, to > from else { return w }
        var gaps = [Double]()
        gaps.reserveCapacity(f.count - 1)
        for i in 1..<f.count { gaps.append((f[i] - f[i - 1]) * 1000) }
        let sorted = gaps.sorted()
        w.renderHz = Double(f.count) / (to - from)
        w.p95FrameMs = sorted[min(Int(Double(sorted.count - 1) * 0.95), sorted.count - 1)]
        w.maxFrameMs = sorted.last ?? 0
        w.droppedPct = Double(gaps.filter { $0 > 25 }.count) / Double(gaps.count) * 100
        return w
    }
}
#endif
