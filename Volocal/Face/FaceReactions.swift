import Foundation

/// F03: one-shot reaction kinds layered over mood and phase. Periodic and interrupted blinks stay in the
/// controller's blinker; `blink` here is the harness / event-triggered one.
enum FaceReaction: String, CaseIterable, Sendable {
    case blink, doubleTake, wince, nod

    var duration: Double {
        switch self {
        case .blink: return 0.18
        case .doubleTake: return 0.55
        case .wince: return 0.35
        case .nod: return 0.45
        }
    }

    /// Envelope 0...1 at normalised time `u` (0...1).
    func envelope(_ u: Float) -> Float {
        let x = min(max(u, 0), 1)
        switch self {
        case .doubleTake: return abs(sinf(2 * .pi * x))   // two pulses
        default: return sinf(.pi * x)
        }
    }

    /// Adds the reaction's effect at envelope `e` onto `p`.
    func apply(_ e: Float, to p: inout ExpressionParams) {
        switch self {
        case .blink: p.upperLid += (0.9 - p.upperLid) * e
        case .doubleTake:
            p.eyeH += 0.3 * e; p.eyeW += 0.1 * e; p.pupil -= 0.25 * e; p.browY += 0.3 * e
        case .wince:
            p.upperLid += 0.3 * e; p.lowerLid += 0.25 * e; p.eyeH -= 0.15 * e; p.mouthCurve -= 0.3 * e; p.squash -= 0.08 * e
        case .nod:
            p.gazeY += 0.25 * e; p.eyeH -= 0.05 * e
        }
    }
}

/// Fixed-capacity ring of active reactions: triggering into a full ring drops the oldest. No allocation after init.
struct ReactionRing: Sendable {
    struct Slot: Sendable { var kind = FaceReaction.blink; var start = 0.0 }
    static let capacity = 4

    private var slots = [Slot](repeating: Slot(), count: ReactionRing.capacity)
    private var head = 0
    private(set) var count = 0

    mutating func trigger(_ kind: FaceReaction, at now: Double) {
        if count == Self.capacity { head = (head + 1) % Self.capacity; count -= 1 }
        slots[(head + count) % Self.capacity] = Slot(kind: kind, start: now)
        count += 1
    }

    /// Drops finished envelopes (stable order, in place).
    mutating func prune(now: Double) {
        var kept = 0
        for i in 0..<count {
            let s = slots[(head + i) % Self.capacity]
            if now - s.start < s.kind.duration {
                slots[(head + kept) % Self.capacity] = s
                kept += 1
            }
        }
        count = kept
    }

    func slot(_ i: Int) -> Slot { slots[(head + i) % Self.capacity] }

    /// Oldest first.
    func forEach(_ body: (Slot) -> Void) { for i in 0..<count { body(slot(i)) } }
}
