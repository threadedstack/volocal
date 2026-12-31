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
    /// largest context measured that stays out of constant paging while the app speaks with the camera on (36864 tokens on the
    /// 4096 MB limit, every model and the projector up; at 47872 there is no memory warning, but the phone pages in more than half
    /// of the seconds and, after launch, reads the voice model back from disk at the start of a sentence; at 36864 none of 18
    /// sentences started slowly). With the inputs the app really passes for the default model (the weights file
    /// 1188.6 MB), that total is: other models 280 + projector and encoder buffer 653.3 + weights 1188.6 + non-KV
    /// buffers 100.5 + KV 432.0 = 2654.4 MB, so the headroom is 4096 - 2654.4 = 1441.6 MB, rounded down to 1441. The default model
    /// then gets the measured size (evidence file above).
    ///
    /// Volocal v5 (the default from 2026-12-30; weights 1030.9 MB, anchor 123.2 MB): with that 1441 MB the formula gave 50,432 tokens, where
    /// the phone failed twice (`docs/ai/evidence/V5SWITCH/`): the reload after a background unload took 3,450 ms against the 3,000 ms budget
    /// (D05), and the C01 engine baseline with a second full-window context drew memory warnings at a 2,690 MB footprint and a Metal
    /// command-buffer failure (`decode(-3)`). Measured reloads by size (`reload-<n>.json`, and D05's own runs): 45,056 tokens 2,826 ms alone but
    /// 3,323 ms in D05 after five turns; 36,864 tokens 2,124 ms (Volocal v4 at the same size: 2,245 ms in D05). The headroom is re-derived at
    /// the one size proven inside the reload budget every time it was measured, 36,864, the KV cache of v4's measured operating point: the room
    /// the formula needs there is (50,432 - 36,864) x 12,288 bytes = 159 MiB less, so 1441 + 159 = 1600 MB. The default model then gets 36,864
    /// (`ContextSizingTests`). The same headroom bounds the background build budget (`MemoryEstimator.buildBudget`), the warning shedding
    /// (`WarningShedding`) and the other catalog models' automatic sizes, which lose the same 159 MiB of room.
    static let headroomBytes: UInt64 = 1600 * 1_048_576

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
