import Foundation

/// D05: n_ctx step-down after a system memory warning. A warning never unloads the model (it would cost seconds and
/// a memory spike while the system is already short); it drops caches and caps n_ctx for the NEXT load/launch.
/// The cap is persisted so the next launch honours it, and cleared by the user raising n_ctx (`clear`).
enum MemoryPressure {
    static let defaultsKey = "mem.nCtxCapAfterWarning"
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    /// The cap in force (nil = none).
    static var nCtxCap: Int? {
        let v = defaults.integer(forKey: defaultsKey)
        return v > 0 ? v : nil
    }

    /// One step below `current` in `ContextInitParams.nCtxSteps` (never below the smallest step).
    static func stepDown(from current: Int) -> Int {
        let steps = ContextInitParams.nCtxSteps
        return steps.last(where: { $0 < current }) ?? steps[0]
    }

    /// Records a warning seen while running at `currentNCtx`; returns the new cap.
    @discardableResult
    static func recordWarning(currentNCtx: Int) -> Int {
        let cap = min(nCtxCap ?? Int.max, stepDown(from: currentNCtx))
        defaults.set(cap, forKey: defaultsKey)
        return cap
    }

    static func clear() { defaults.removeObject(forKey: defaultsKey) }

    /// n_ctx a load actually uses: the request, lowered to the cap.
    static func effectiveNCtx(requested: Int) -> Int { min(requested, nCtxCap ?? requested) }
}

/// What the estimator predicted for the loaded model against what the load measured (`[mem] est= actual=`).
struct LoadEstimateReport: Sendable {
    var estimateMB: Double
    var actualMB: Double
    var errorPercent: Double?
    var arch: String
    var source: String
    var json: [String: Any] {
        ["estMB": estimateMB, "actualMB": actualMB, "errorPercent": errorPercent ?? NSNull(), "arch": arch, "source": source]
    }
}

/// Residency events the LLM provider reports so the manager's `ModelLoadState` follows background parking.
enum LLMResidencyEvent: Sendable { case parked, reloading, resident, failed(String) }
