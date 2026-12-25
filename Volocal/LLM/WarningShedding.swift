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

    /// What is resident at a settled full window beyond what the sizing counts and beyond the checkpoints, measured on the iPhone 13 Pro Max
    /// (default model, projector up, camera on, the window full, at the moment the system's own warning arrived, so before anything was
    /// shed): footprint minus (`otherModelsBytes` + projector and encoder buffer + the estimate's own footprint) minus the checkpoints held.
    /// Run 1: 2071.2 - (280 + 653.3 + 505.0) - 413.0 = 219.9 MB; run 2: 2069.8 - (280 + 653.3 + 505.0) - 429.1 = 202.4 MB
    /// (docs/ai/evidence/CKPT/design-point.json). The largest of the runs, rounded up to a whole MB, as `ContextSizing.otherModelsBytes` is.
    static let settledExtraBytes: UInt64 = 220 * 1_048_576

    /// The available memory of a process at its design point: the limit minus what the plan puts in the footprint (`plannedFootprintBytes` =
    /// other models + projector and encoder buffer + the estimate's footprint, the terms `ContextSizing.automatic` counts, with the mapped
    /// weights outside it as the estimate's `footprintBytes` is), the checkpoints it holds, and the measured extra of a settled window.
    static func plannedAvailable(limitBytes: UInt64, plannedFootprintBytes: UInt64, checkpointBytes: UInt64) -> UInt64 {
        let used = plannedFootprintBytes + checkpointBytes + settledExtraBytes
        return limitBytes > used ? limitBytes - used : 0
    }

    /// How far the process is short of its design point: 0 inside it (a warning at the design point frees nothing), and exactly what it
    /// exceeds the plan by otherwise.
    static func excess(availableBytes: UInt64, plannedAvailableBytes: UInt64) -> UInt64 {
        plannedAvailableBytes > availableBytes ? plannedAvailableBytes - availableBytes : 0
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
