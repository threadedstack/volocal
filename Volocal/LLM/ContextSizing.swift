import Foundation

private let logger = VLog.logger("mem")

/// The context size of a model (spec 4A, memory): the user's own value for that model when set, otherwise the automatic one,
/// `min(trained length, what fits in memory)`, computed once when the model loads and never lowered afterwards.
enum ContextSizing {
    /// A prompt needs room for the persona, the history and the reply: the automatic size is never below this (or the trained
    /// length when that is smaller).
    static let minimum = 2048
    /// llama.cpp pads the context to a multiple of this.
    static let granularity = 256

    /// The share of the memory ceiling that the projected total (others + weights + fixed costs + KV) may reach. It is below the
    /// 0.70 of `ModelFit.fitsFraction` because iOS sends memory warnings (which free the vision projector) before the jetsam
    /// ceiling is reached. Measured on the iPhone 13 Pro Max (ceiling 4096 MB, entitled): an automatic 47872-token context projected
    /// at 0.70 of the ceiling drew a warning every ~40 s, a 4096-token context projected at 0.57 drew none. 0.60 is the largest
    /// share kept clear of the warning side of that measurement; the loaded size is checked for warnings on the phone.
    static let budgetFraction = 0.60

    /// What fits: the KV cache may use what is left of `budgetFraction` of the memory ceiling after everything else (the app, speech
    /// models, `reserveBytes` for the vision projector, the weights and the fixed costs). A model without a KV cache (no attention
    /// layers) is limited by its trained length alone.
    static func automatic(geometry: ModelGeometry?, trained: Int, weightsBytes: UInt64, params: ContextInitParams, anchorMB: Double?,
                          ceilingBytes: UInt64, othersBytes: UInt64, reserveBytes: UInt64 = 0) -> Int {
        let trained = trained > 0 ? trained : minimum
        guard let g = geometry else { return min(trained, minimum) }
        let perToken = MemoryEstimator.kvBytesPerToken(g, params: params)
        guard perToken > 0 else { return trained }
        let base = MemoryEstimator.estimate(geometry: g, weightsBytes: weightsBytes, params: params, anchorMB: anchorMB)
        let used = othersBytes + reserveBytes + base.totalBytes - base.kvBytes   // everything but the KV cache
        let budget = UInt64(budgetFraction * Double(ceilingBytes))
        let room = budget > used ? Double(budget - used) : 0
        let fitting = Int(room / perToken) / granularity * granularity
        return max(min(trained, minimum), min(trained, fitting))
    }

    /// The size a load uses: the user's value (at most the trained length) or the automatic one.
    static func effective(userValue: Int, automatic: Int, trained: Int) -> Int {
        guard userValue > 0 else { return automatic }
        return trained > 0 ? min(userValue, trained) : userValue
    }
}
