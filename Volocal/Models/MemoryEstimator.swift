import Foundation

private let logger = VLog.logger("mem")

/// D05 estimate of what one LLM costs on this device, split by cause so each part can be checked against the
/// `phys_footprint` growth measured around `llama_init_from_model`.
struct MemoryEstimate: Equatable, Sendable {
    /// `llama_model_size` / file size: mmap'd, Metal-wrapped weights. They do not show in `phys_footprint` growth
    /// (A00) but are budgeted fully against the ceiling (plan decision 5).
    var weightsBytes: UInt64
    /// KV cache of the attention layers at the chosen n_ctx and cache type.
    var kvBytes: UInt64
    /// Worst-case graph reserve: the logit/output tensor `n_ubatch x n_vocab x 4 B` (R2).
    var computeBytes: UInt64
    /// Recurrent/conv state of hybrid layers.
    var recurrentBytes: UInt64
    /// Tokenizer, sampler and runtime bookkeeping.
    var fixedBytes: UInt64
    /// "formula" (geometry), "measured" (an on-device `measuredResidentMB` exceeded the formula) or "coarse"
    /// (no geometry known: flat allowance).
    var source: String
    /// V01: the vision projector file (mmap'd, Metal-wrapped like the weights) and the encoder compute buffer. Both are 0
    /// unless the estimate was made `withVision`, because the projector is loaded only while the camera is on.
    var projectorBytes: UInt64 = 0
    var encoderBytes: UInt64 = 0

    /// What the load is expected to add to `phys_footprint` (the part comparable with the measured delta).
    var footprintBytes: UInt64 { kvBytes + computeBytes + recurrentBytes + fixedBytes }
    /// What the budget reserves for the model: weights plus everything above, plus the projector and its encoder buffer for vision use.
    var totalBytes: UInt64 { weightsBytes + footprintBytes + projectorBytes + encoderBytes }

    /// The same estimate counting a projector of `projectorBytes` plus `MemoryEstimator.visionEncoderBufferBytes`.
    func withVision(projectorBytes: UInt64) -> MemoryEstimate {
        var e = self
        e.projectorBytes = projectorBytes
        e.encoderBytes = MemoryEstimator.visionEncoderBufferBytes
        return e
    }

    var json: [String: Any] {
        ["weightsMB": MemoryBudget.mb(weightsBytes), "kvMB": MemoryBudget.mb(kvBytes), "computeMB": MemoryBudget.mb(computeBytes),
         "recurrentMB": MemoryBudget.mb(recurrentBytes), "fixedMB": MemoryBudget.mb(fixedBytes),
         "projectorMB": MemoryBudget.mb(projectorBytes), "encoderMB": MemoryBudget.mb(encoderBytes),
         "footprintMB": MemoryBudget.mb(footprintBytes), "totalMB": MemoryBudget.mb(totalBytes), "source": source]
    }
}

/// Whether this process has already initialised the Metal GPU runtime (device, queues, shader library). The first
/// Metal user pays that one-time `phys_footprint` cost; once TTS no longer runs on the GPU (AU03) it is the LLM load.
enum MetalRuntime {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var warm = false
    static var isWarm: Bool { lock.lock(); defer { lock.unlock() }; return warm }
    static func markWarm() { lock.lock(); warm = true; lock.unlock() }
}

enum MemoryEstimator {
    /// One-time Metal runtime init charged to the first GPU model load of a process. The settled growth of that
    /// load (Qwen3.5 2B, first Metal user, iPhone 13 Pro Max) is 102.8 / 109 / 113.5 / 118 / 130.2 / 144.7 MB across
    /// six runs (median 115.75 MB, spread +-20 MB from allocator and page-cache state); 97 MB warm anchor + 20 MB
    /// puts the estimate at the median so the spread, not a single run, decides the error.
    static let metalInitBytes: UInt64 = 20_000_000

    /// Tokenizer tables, sampler chain, Metal pipeline state and allocator slack (calibrated on the iPhone 13 Pro Max).
    static let fixedOverheadBytes: UInt64 = 14_000_000
    /// V01 placeholder for the vision encoder's compute buffer at the 512 px on-request image (300 MB). V02 measures the real
    /// value on the iPhone (`[vision] encode footprint_delta_mb=`) and replaces this constant with it.
    static let visionEncoderBufferBytes: UInt64 = 16_777_216   // ONE constant (fit reads it): iPhone 13 Pro Max measured encode growth 5-12.5 MB (the first 512 px encode adds ~0, the projector's own 705 MB is the load delta), rounded up to 16 MB; docs/ai/evidence/V02/V02-encode-footprint.json

    /// Flat non-weight allowance when nothing is known about the architecture (online catalog entries).
    static let coarseOverheadBytes: UInt64 = 400_000_000

    static func kvElementBytes(_ t: KVCacheType) -> Double {
        switch t { case .f16: return 2; case .q8_0: return 34.0 / 32; case .q4_0: return 18.0 / 32 }
    }

    /// The context the catalog's `measuredLoadMB` anchors were measured at.
    static let anchorNCtx = 2048

    /// KV cache bytes one token of context takes (attention layers only).
    static func kvBytesPerToken(_ g: ModelGeometry, params: ContextInitParams) -> Double {
        Double(g.attnLayers * g.kvHeads) * (Double(g.keyLength) * kvElementBytes(params.cacheTypeK) + Double(g.valueLength) * kvElementBytes(params.cacheTypeV))
    }

    /// Pure estimate. `measuredMB` is an on-device `ResidentMeasurements` value for exactly this
    /// (model, n_ctx, n_ubatch, KV, FA); it can only raise the formula, never lower it.
    static func estimate(geometry g: ModelGeometry?, weightsBytes: UInt64, params: ContextInitParams, measuredMB: Double? = nil,
                         anchorMB: Double? = nil, metalCold: Bool = false) -> MemoryEstimate {
        guard let g else {
            return MemoryEstimate(weightsBytes: weightsBytes, kvBytes: 0, computeBytes: 0, recurrentBytes: 0,
                                  fixedBytes: coarseOverheadBytes, source: "coarse")
        }
        let ub = params.resolvedNUBatch(vocabSize: g.nVocab)
        let kvPerToken = kvBytesPerToken(g, params: params)
        var e = MemoryEstimate(weightsBytes: weightsBytes, kvBytes: UInt64(kvPerToken * Double(params.nCtx > 0 ? params.nCtx : anchorNCtx)),   // automatic = not yet decided: the size the anchor was measured at
                               computeBytes: UInt64(ub) * UInt64(g.nVocab) * 4, recurrentBytes: UInt64(g.recurrentBytes),
                               fixedBytes: fixedOverheadBytes, source: "formula")
        // Anchored: the catalog entry carries the `phys_footprint` growth measured on the iPhone for the default
        // config (`measuredLoadMB`); other configs move it by the formula's difference. The raw formula alone is off
        // by up to ~2x per architecture (the logit reserve and KV pages are only partly resident after a load).
        if let a = anchorMB, a > 0 {
            var ref = ContextInitParams(); ref.nCtx = anchorNCtx
            let at = estimate(geometry: g, weightsBytes: weightsBytes, params: ref)
            let shift = Int64(a * 1_048_576) - Int64(at.footprintBytes)
            if shift >= 0 { e.fixedBytes += UInt64(shift) } else {
                // the measurement is below the formula: the logit reserve is the part that is only partly resident
                let cut = min(e.computeBytes, UInt64(-shift))
                e.computeBytes -= cut
                e.fixedBytes -= min(e.fixedBytes, UInt64(-shift) - cut)
            }
            e.source = "anchored"
        }
        // Anchors and the formula describe a load into a process whose Metal runtime is already up; the first GPU
        // load also pays the runtime init.
        if metalCold, params.nGpuLayers > 0 { e.fixedBytes += metalInitBytes }
        if let m = measuredMB, m > 0 {
            let measured = UInt64(m * 1_048_576)
            if measured > e.footprintBytes { e.fixedBytes += measured - e.footprintBytes; e.source = "measured" }
        }
        return e
    }

    /// Estimate for a catalog id / file name: geometry from the downloaded file (header walk) or the catalog entry.
    static func estimate(_ r: ModelResolution, params: ContextInitParams) -> MemoryEstimate {
        let geo = r.path.flatMap { ModelGeometry.read(path: $0) } ?? r.entry?.geometry
        var measured: Double?
        if let p = r.path {
            let ub = params.resolvedNUBatch(vocabSize: geo?.nVocab ?? 0)
            measured = ResidentMeasurements.shared.value(ResidentMeasurements.key(
                model: p, nCtx: params.nCtx, nUBatch: ub, kvK: params.cacheTypeK, kvV: params.cacheTypeV, fa: params.flashAttn == .enabled))
        }
        return estimate(geometry: geo, weightsBytes: r.fileBytes, params: params, measuredMB: measured, anchorMB: r.entry?.measuredLoadMB,
                        metalCold: !MetalRuntime.isWarm)
    }

    /// Relative error `(est - actual) / actual` in percent, nil when there is no actual.
    static func errorPercent(estimateBytes: UInt64, actualBytes: UInt64) -> Double? {
        guard actualBytes > 0 else { return nil }
        return ((Double(estimateBytes) - Double(actualBytes)) / Double(actualBytes) * 1000).rounded() / 10
    }
}

extension ModelFit {
    /// Plan decision 5(f): `fits` while the projected footprint is at most 70% of the ceiling, `tight` (soft
    /// warning) up to 85%, `wontFit` above. There is no force override.
    static let fitsFraction = 0.70
    static let tightFraction = 0.85

    static func classify(projectedBytes: UInt64, ceilingBytes: UInt64) -> ModelFit {
        guard ceilingBytes > 0 else { return .wontFit }
        let p = Double(projectedBytes), c = Double(ceilingBytes)
        if p <= fitsFraction * c { return .fits }
        if p <= tightFraction * c { return .tight }
        return .wontFit
    }
}

// MARK: - The fit check of the background build (context plan 4.4)

extension MemoryEstimator {
    /// Bytes a context of `cells` adds on the loaded weights: its KV cache, the logit reserve and the recurrent state (no weights, no tokenizer).
    static func buildContextBytes(geometry: ModelGeometry?, params: ContextInitParams, cells: Int) -> UInt64 {
        var p = params; p.nCtx = cells; p.nSeqMax = 1; p.kvUnified = false
        let e = estimate(geometry: geometry, weightsBytes: 0, params: p)
        return e.kvBytes + e.computeBytes + e.recurrentBytes
    }

    /// What the app may use: the launch limit less the headroom of `ContextSizing`.
    static func buildBudget(limit: UInt64 = MemoryBudget.launchLimit) -> UInt64 {
        limit > ContextSizing.headroomBytes ? limit - ContextSizing.headroomBytes : 0
    }

    /// The check at the trigger: what the app holds now plus what the build adds (a second context's memory, the checkpoints of the
    /// build's sequence) stays inside the budget.
    static func fitsBuild(extraBytes: UInt64, footprint: UInt64, limit: UInt64 = MemoryBudget.launchLimit) -> Bool {
        footprint + extraBytes <= buildBudget(limit: limit)
    }

    /// The most cells a second context may have at the trigger: what is left under the budget after `extraBytes` (the build's checkpoints),
    /// less the context's own non-KV memory, over the KV bytes per cell, in the multiples llama pads a context to. 0 when not even that fits.
    static func maxBuildContextCells(geometry: ModelGeometry?, params: ContextInitParams, extraBytes: UInt64, footprint: UInt64, limit: UInt64 = MemoryBudget.launchLimit) -> Int {
        let budget = buildBudget(limit: limit)
        guard budget > footprint + extraBytes else { return 0 }
        let room = budget - footprint - extraBytes
        let fixed = buildContextBytes(geometry: geometry, params: params, cells: 0)
        guard room > fixed, let g = geometry else { return 0 }
        let perCell = kvBytesPerToken(g, params: params)
        guard perCell > 0 else { return Int.max }
        return Int(Double(room - fixed) / perCell) / ContextSizing.granularity * ContextSizing.granularity
    }
}
