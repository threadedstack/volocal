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

    /// The design point's available memory: the limit minus what the plan puts in the footprint (`plannedFootprintBytes` = other models +
    /// projector and encoder buffer + the estimate's footprint, the terms `ContextSizing.automatic` counts, the mapped weights outside it as
    /// the estimate's `footprintBytes` is), the checkpoints held now, and `extraBytes`: what the app itself measured resident beyond those two
    /// (`SettledExtra`; 0 until it has measured, which sheds more: the safe side). Signed: with the projector not loaded the plan is above
    /// what is resident.
    static func plannedAvailable(limitBytes: UInt64, plannedFootprintBytes: UInt64, checkpointBytes: UInt64, extraBytes: Int64) -> UInt64 {
        let used = Int64(clamping: plannedFootprintBytes) + Int64(clamping: checkpointBytes) + extraBytes
        return used < Int64(clamping: limitBytes) ? UInt64(Int64(clamping: limitBytes) - max(used, 0)) : 0
    }

    /// How far the process is short of its design point: 0 inside it (a warning at the design point frees nothing), and exactly what it
    /// exceeds the plan by otherwise.
    static func excess(availableBytes: UInt64, plannedAvailableBytes: UInt64) -> UInt64 {
        plannedAvailableBytes >= availableBytes + measurementToleranceBytes ? plannedAvailableBytes - availableBytes : 0
    }

    /// `MemoryBudget.settledReading` calls two footprint reads equal when they differ by less than this, and the settled extra behind the design point is recorded
    /// from such a read: a shortfall under it is reading noise, not memory the process is short of.
    static let measurementToleranceBytes: UInt64 = 524_288

    /// The excess after the background build was dropped (4.5: on every warning the side sequence and the job's progress go): the bytes it held
    /// (`buildBytes`: its second context and its checkpoints) are given back, so the cheapest set only has to cover what is left of the excess.
    static func excess(availableBytes: UInt64, plannedAvailableBytes: UInt64, buildBytesDropped buildBytes: UInt64) -> UInt64 {
        excess(availableBytes: availableBytes + buildBytes, plannedAvailableBytes: plannedAvailableBytes)
    }

    /// The cheapest set (projector and checkpoints) whose bytes cover `excess`; everything when nothing covers it, nothing when `excess` is 0.
    /// Each lost checkpoint costs the tokens between it and the largest one kept below it (0 when none), over `readTokensPerSecond`.
    static func plan(excess: UInt64, checkpoints: [Checkpoint], projectorBytes: UInt64, projectorRebuildSeconds: Double,
                     readTokensPerSecond: Double) -> Plan {
        guard excess > 0 else { return Plan() }
        let rate = max(readTokensPerSecond, 1e-9)
        let n = checkpoints.count
        var best: Plan?
        var fallback = Plan()
        for mask in 0..<(1 << (n + 1)) {
            var p = Plan()
            p.dropProjector = mask & 1 == 1 && projectorBytes > 0
            if mask & 1 == 1 && projectorBytes == 0 { continue }
            var dropped: [Checkpoint] = [], kept: [Checkpoint] = []
            for (i, c) in checkpoints.enumerated() {
                if mask & (2 << i) != 0 { p.dropCheckpoints.insert(c.kind); p.freedBytes += c.bytes; dropped.append(c) } else { kept.append(c) }
            }
            if p.dropProjector { p.freedBytes += projectorBytes }
            // A dropped checkpoint is the restore point the next read starts from when the ones above it cannot be used (the history changed
            // before them, a restore failed): without it that read starts at the checkpoint below it, or at 0. So each costs the tokens
            // between it and the largest checkpoint kept below it (the newest one is also the one the very next turn restores).
            let reread = dropped.reduce(0) { sum, d in sum + d.tokens - (kept.filter { $0.tokens < d.tokens }.map(\.tokens).max() ?? 0) }
            p.rebuildSeconds = (p.dropProjector ? projectorRebuildSeconds : 0) + Double(reread) / rate
            if p.freedBytes > fallback.freedBytes { fallback = p }
            guard p.freedBytes >= excess else { continue }
            if let b = best, b.rebuildSeconds < p.rebuildSeconds || (b.rebuildSeconds == p.rebuildSeconds && b.freedBytes <= p.freedBytes) { continue }
            best = p
        }
        return best ?? fallback
    }
}


/// What the loaded model holds beyond the plan and its checkpoints (compute buffers, dirty weight pages, image cache, allocator slack): it grows
/// with the model and the context size, so the app measures it. Recorded after every completed turn (no generation in flight; the checkpoints
/// of that turn made, the speech and the camera running as in use): `footprint - plannedFootprint - checkpoints held`. That state is the
/// reference because it is the one the app settles to between turns, with everything the next turn reuses resident. One value per
/// (model file, n_ctx, projector loaded or not), the largest settled value of the current load kept, in the app's own storage so a relaunch has it.
enum SettledExtra {
    static let storeKey = "warningSettledExtraBytes"

    static func key(model: String, nCtx: Int, projectorLoaded: Bool) -> String { "\(model)|\(nCtx)|\(projectorLoaded ? "proj" : "text")" }

    static func observed(footprint: UInt64, plannedFootprint: UInt64, checkpoints: UInt64) -> Int64 {
        Int64(clamping: footprint) - Int64(clamping: plannedFootprint) - Int64(clamping: checkpoints)
    }

    /// What to store for a recording: within a load the largest settled value shown so far. Every recording is taken after the footprint has
    /// settled, so each one is a state the app really sits in between turns (measured on the phone: 175, 187 and 216 MB in the three turns of one
    /// load, and the 216 MB state held steady); a warning in such a state is within the design point, and a value below it would make the
    /// app's own settled states routinely look like excess. Nothing above what the load has shown is hidden.
    static func merged(previous: Int64?, observed: Int64) -> Int64 { previous.map { max($0, observed) } ?? observed }

    static func record(_ bytes: Int64, key: String, defaults: UserDefaults = .standard) {
        var d = (defaults.dictionary(forKey: storeKey) as? [String: Double]) ?? [:]
        d[key] = Double(bytes)
        defaults.set(d, forKey: storeKey)
    }

    /// The recorded value for `key`; nil before the app has measured one.
    static func read(key: String, defaults: UserDefaults = .standard) -> Int64? {
        ((defaults.dictionary(forKey: storeKey) as? [String: Double])?[key]).map { Int64($0) }
    }
}


/// Bytes a shed freed that the system has not handed back yet: the allocator and Metal return memory a while after a free, so the footprint
/// still counts it. How much has come back is how far the footprint has fallen below its value when the shed was decided; at that very value
/// nothing has come back yet and all of it is pending (a second warning right behind the first sees exactly this). Above that value the memory was
/// used again, so nothing is pending.
struct PendingReturn: Equatable {
    let footprintAtShed: UInt64
    let bytes: UInt64

    func pending(footprintNow: UInt64) -> UInt64 {
        guard footprintNow <= footprintAtShed else { return 0 }
        let returned = footprintAtShed - footprintNow
        return bytes > returned ? bytes - returned : 0
    }
}
