@preconcurrency import CoreML
import Foundation

/// Type-erased holder of the iOS 18 stateful types, so callers need no availability checks.
typealias PocketTtsStatefulBox = AnyObject & Sendable

/// The two functions of the stateful FlowLM model (iOS 18+). Both are loaded from the same `.mlmodelc`, and one
/// `MLState` (made by either) is passed to both.
@available(iOS 18.0, macOS 15.0, *)
final class StatefulFlowLM: @unchecked Sendable {
    let step: MLModel
    let prefill: MLModel

    init(url: URL, computeUnits: MLComputeUnits) throws {
        func load(_ function: String) throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = computeUnits
            config.functionName = function
            return try MLModel(contentsOf: url, configuration: config)
        }
        step = try load("step")
        prefill = try load("prefill")
    }

    func makeState() -> MLState { prefill.makeState() }
}

/// One KV cache: the `MLState` plus the next free slot. A class, so the cached voice state and the copies made
/// from it are distinct objects the generator mutates in place.
@available(iOS 18.0, macOS 15.0, *)
final class StatefulKV: @unchecked Sendable {
    let state: MLState
    var position: Int
    init(state: MLState, position: Int) { self.state = state; self.position = position }

    /// A fresh state holding a copy of the six caches (about 2 ms), for one sentence.
    func clone(using flow: StatefulFlowLM) throws -> StatefulKV {
        let copy = flow.makeState()
        var failure: String?
        for i in 0..<PocketTtsConstants.kvCacheLayers {
            state.withMultiArray(for: "cache\(i)") { src in
                copy.withMultiArray(for: "cache\(i)") { dst in
                    guard src.dataType == dst.dataType, src.count == dst.count else { failure = "cache\(i) layout differs"; return }
                    src.withUnsafeBytes { s in dst.withUnsafeMutableBytes { d, _ in d.copyMemory(from: s) } }
                }
            }
        }
        if let failure { throw PocketTTSError.processingFailed("Stateful KV clone failed: \(failure)") }
        return StatefulKV(state: copy, position: position)
    }
}

extension PocketTtsSynthesizer {

    /// Prefill with the voice tokens only (cache slots 0..<promptLength), for reuse across sentences.
    static func statefulPrefillVoice(voiceData: PocketTtsVoiceData, flow: PocketTtsStatefulBox) async throws -> KVCacheState {
        guard #available(iOS 18.0, macOS 15.0, *), let flow = flow as? StatefulFlowLM else { throw unsupported() }
        let kv = StatefulKV(state: flow.makeState(), position: 0)
        let dim = PocketTtsConstants.embeddingDim
        try await statefulPrefill(kv, flow: flow, tokenCount: voiceData.promptLength) { index, dst in
            voiceData.audioPrompt.withUnsafeBufferPointer { dst.update(from: $0.baseAddress! + index * dim, count: dim) }
        }
        logger.info("Voice KV cache prefilled to position \(kv.position) (stateful)")
        var state = KVCacheState(caches: [], positions: [])
        state.stateful = kv
        return state
    }

    /// Clone the cached voice state (or prefill the voice when none is cached) and prefill the text tokens on it.
    static func statefulPrefillText(
        voiceData: PocketTtsVoiceData, textEmbeddings: [[Float]], flow: PocketTtsStatefulBox, cachedVoiceState: KVCacheState?
    ) async throws -> KVCacheState {
        guard #available(iOS 18.0, macOS 15.0, *), let flow = flow as? StatefulFlowLM else { throw unsupported() }
        let voice: KVCacheState
        if let cachedVoiceState { voice = cachedVoiceState } else { voice = try await statefulPrefillVoice(voiceData: voiceData, flow: flow) }
        guard let base = voice.stateful as? StatefulKV else { throw unsupported() }
        let kv = try base.clone(using: flow)
        let dim = PocketTtsConstants.embeddingDim
        try await statefulPrefill(kv, flow: flow, tokenCount: textEmbeddings.count) { index, dst in
            textEmbeddings[index].withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: dim) }
        }
        logger.info("KV cache prefilled to position \(kv.position)\(cachedVoiceState != nil ? " (voice cached)" : "") (stateful)")
        var state = KVCacheState(caches: [], positions: [])
        state.stateful = kv
        return state
    }

    /// Whether the cache still has a free slot for one more generation step.
    static func statefulHasRoom(_ state: KVCacheState) -> Bool {
        guard #available(iOS 18.0, macOS 15.0, *), let kv = state.stateful as? StatefulKV else { return true }
        return kv.position < PocketTtsConstants.kvCacheMaxLen
    }

    /// One generation step: the previous latent (NaN = BOS) in, the transformer output and EOS logit out. The
    /// step's own K/V is written into the state at `position`, which then advances by one.
    static func runStatefulStep(
        sequence: MLMultiArray, bosEmb: MLMultiArray, state: KVCacheState, flow: PocketTtsStatefulBox
    ) async throws -> (transformerOut: MLMultiArray, eosLogit: Float) {
        guard #available(iOS 18.0, macOS 15.0, *), let flow = flow as? StatefulFlowLM,
            let kv = state.stateful as? StatefulKV
        else { throw unsupported() }
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        position[0] = NSNumber(value: kv.position)
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "sequence": sequence, "bos_emb": bosEmb, "position": position,
        ])
        let output = try await flow.step.prediction(from: input, using: kv.state, options: MLPredictionOptions())
        guard let x = output.featureValue(for: "x")?.multiArrayValue else {
            throw PocketTTSError.processingFailed("Missing stateful step transformer output")
        }
        guard let eos = output.featureValue(for: "is_eos")?.multiArrayValue else {
            throw PocketTTSError.processingFailed("Missing stateful step EOS logit")
        }
        kv.position += 1
        return (x, eos[0].floatValue)
    }

    // MARK: - Private

    @available(iOS 18.0, macOS 15.0, *)
    private static func statefulPrefill(
        _ kv: StatefulKV, flow: StatefulFlowLM, tokenCount: Int,
        copyToken: (Int, UnsafeMutablePointer<Float>) -> Void
    ) async throws {
        let dim = PocketTtsConstants.embeddingDim
        let capacity = PocketTtsConstants.kvCacheMaxLen
        let cond = try MLMultiArray(
            shape: [1, NSNumber(value: PocketTtsStatefulPrefill.chunkTokens), NSNumber(value: dim)], dataType: .float32)
        let condPtr = cond.dataPointer.bindMemory(to: Float.self, capacity: cond.count)
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        let input = try MLDictionaryFeatureProvider(dictionary: ["cond": cond, "position": position])
        for chunk in PocketTtsStatefulPrefill.plan(tokenCount: tokenCount, startPosition: kv.position) {
            guard PocketTtsStatefulPrefill.fits(chunk, capacity: capacity) else {
                throw PocketTTSError.processingFailed("Stateful prefill exceeds the KV cache (\(chunk.position + chunk.count) > \(capacity))")
            }
            PocketTtsStatefulPrefill.fill(condPtr, dim: dim, chunk: chunk, copyToken: copyToken)
            position[0] = NSNumber(value: chunk.position)
            _ = try await flow.prefill.prediction(from: input, using: kv.state, options: MLPredictionOptions())
            kv.position = chunk.position + chunk.count
        }
    }

    private static func unsupported() -> PocketTTSError {
        PocketTTSError.processingFailed("Stateful FlowLM is not available here")
    }
}
