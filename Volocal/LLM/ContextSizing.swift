import Foundation

private let logger = VLog.logger("mem")

/// The context size of a model (spec 4A, memory): the user's own value for that model when set, otherwise the automatic one,
/// `min(trained length, what fits in memory)`, computed once when the model loads.
enum ContextSizing {
    /// llama.cpp pads the context to a multiple of this.
    static let granularity = 256

    /// What stays resident beside the chat model, measured on the iPhone 13 Pro Max (docs/ai/evidence/CTX/ctx-fit-measurements.json):
    /// the app before any model (46 MB), speech recognition (129 MB), speech synthesis (78 MB) and the search embedder (27 MB),
    /// each the largest of the runs. Fixed numbers, so the automatic size never depends on what happens to be resident.
    static let otherModelsBytes: UInt64 = 280 * 1_048_576

    /// Memory the app leaves unused: the jetsam limit (`MemoryBudget.launchLimit`) minus the formula's own resident total at the
    /// largest context measured with no memory warning (47872 tokens on the 4096 MB limit, every model and the projector up). That
    /// total is the sum of the terms below: other models 280 + projector and encoder buffer 653.3 + weights 1255.7 + non-KV buffers
    /// 73 + KV 561.0 = 2823.0 MB, so the headroom is 4096 - 2823 = 1273 MB. Taken from the formula's own total, not from the phone's
    /// 2870 MB reading, so the formula gives exactly the measured size for the measured case (evidence file above).
    static let headroomBytes: UInt64 = 1273 * 1_048_576

    /// What fits: the KV cache gets what is left of the launch limit after the headroom, the other models, the projector
    /// (`reserveBytes`), the weights and the fixed costs, divided by the KV bytes per token. All of it is a fixed number or comes from
    /// the GGUF, so a model gets the same size at boot, after a reload and after a relaunch. A model without a KV cache (no
    /// attention layers) is limited by its trained length alone.
    static func automatic(geometry: ModelGeometry?, trained: Int, weightsBytes: UInt64, params: ContextInitParams, anchorMB: Double?,
                          reserveBytes: UInt64 = 0, limitBytes: UInt64 = MemoryBudget.launchLimit) -> Int {
        // No geometry means no KV numbers to size from; the model's own trained length is all there is.
        guard let g = geometry else { return trained }
        let perToken = MemoryEstimator.kvBytesPerToken(g, params: params)
        guard perToken > 0 else { return trained }   // no KV cache to grow
        let base = MemoryEstimator.estimate(geometry: g, weightsBytes: weightsBytes, params: params, anchorMB: anchorMB)
        let used = otherModelsBytes + reserveBytes + base.totalBytes - base.kvBytes   // everything but the KV cache
        let budget = limitBytes > headroomBytes ? limitBytes - headroomBytes : 0
        let room = budget > used ? Double(budget - used) : 0
        let fitting = Int(room / perToken) / granularity * granularity
        return trained > 0 ? min(trained, max(granularity, fitting)) : max(granularity, fitting)
    }

    /// The size a load uses: the user's value (at most the trained length) or the automatic one.
    static func effective(userValue: Int, automatic: Int, trained: Int) -> Int {
        guard userValue > 0 else { return automatic }
        return trained > 0 ? min(userValue, trained) : userValue
    }
}
