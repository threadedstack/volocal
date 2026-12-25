import Foundation

/// What a memory warning frees (spec 4A, memory). The warning is the system's, not the process limit's: the sizing (`ContextSizing`) keeps
/// `headroomBytes` free beyond the mapped weights, so a warning that arrives with at least that much still available to the process is
/// not a reason to drop anything. Only the distance the process is short of that floor (`excess`) is freed, and what is freed is the
/// set that costs the least to rebuild: the projector reloads in `loadMs` without touching the window, a lost checkpoint makes the
/// next turn read the tokens between the best checkpoint left and the newest one again, at the measured reading speed.
enum WarningShedding {
    struct Checkpoint: Equatable {
        let kind: CheckpointKind
        let tokens: Int
        let bytes: UInt64
    }

    struct Plan: Equatable {
        var dropProjector = false
        var dropCheckpoints: Set<CheckpointKind> = []
        var freedBytes: UInt64 = 0
        /// Seconds the next turn pays to rebuild what is dropped.
        var rebuildSeconds = 0.0
    }

    /// How far the process is short of the floor the sizing keeps: `available` should be at least the headroom plus the weights (the weights
    /// are mapped, so they sit outside the footprint the limit counts, but are part of the total the headroom was measured against).
    static func excess(availableBytes: UInt64, weightsBytes: UInt64, headroomBytes: UInt64 = ContextSizing.headroomBytes) -> UInt64 {
        let floor = headroomBytes + weightsBytes
        return floor > availableBytes ? floor - availableBytes : 0
    }

    /// The cheapest set (projector and checkpoints) whose bytes cover `excess`; everything when nothing covers it, nothing when `excess` is 0.
    /// Losing checkpoints costs the tokens between the largest one kept (0 when none) and the largest one held, over `readTokensPerSecond`.
    static func plan(excess: UInt64, checkpoints: [Checkpoint], projectorBytes: UInt64, projectorRebuildSeconds: Double,
                     readTokensPerSecond: Double) -> Plan {
        guard excess > 0 else { return Plan() }
        let rate = max(readTokensPerSecond, 1e-9)
        let top = checkpoints.map(\.tokens).max() ?? 0
        let n = checkpoints.count
        var best: Plan?
        var fallback = Plan()
        for mask in 0..<(1 << (n + 1)) {
            var p = Plan()
            p.dropProjector = mask & 1 == 1 && projectorBytes > 0
            if mask & 1 == 1 && projectorBytes == 0 { continue }
            var kept = 0
            for (i, c) in checkpoints.enumerated() {
                if mask & (2 << i) != 0 { p.dropCheckpoints.insert(c.kind); p.freedBytes += c.bytes } else { kept = max(kept, c.tokens) }
            }
            if p.dropProjector { p.freedBytes += projectorBytes }
            p.rebuildSeconds = (p.dropProjector ? projectorRebuildSeconds : 0) + (p.dropCheckpoints.isEmpty ? 0 : Double(top - kept) / rate)
            if p.freedBytes > fallback.freedBytes { fallback = p }
            guard p.freedBytes >= excess else { continue }
            if let b = best, b.rebuildSeconds < p.rebuildSeconds || (b.rebuildSeconds == p.rebuildSeconds && b.freedBytes <= p.freedBytes) { continue }
            best = p
        }
        return best ?? fallback
    }
}
