@preconcurrency import CoreML
import Foundation

/// Type-erased holder of the iOS 18 stateful types, so callers need no availability checks.
typealias PocketTtsStatefulBox = AnyObject & Sendable

/// The stateful FlowLM model (iOS 18+). Only its 16-token `prefill` function is loaded: Core ML compiles each
/// function of the model into its own program with its own copy of the 288 MB of weights, and one copy is enough.
/// A generation step is the same function with its one token in row 0: a row attends only to the slots up to
/// its own, so row 0 of the output is what the `step` function returns.
@available(iOS 18.0, macOS 15.0, *)
final class StatefulFlowLM: @unchecked Sendable {
    let model: MLModel
    /// The `step` function's input layer (latent → embedding), applied here.
    let inputLayer: PocketTtsStatefulModel.InputLayer

    init(url: URL, computeUnits: MLComputeUnits) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        config.functionName = "prefill"
        model = try MLModel(contentsOf: url, configuration: config)
        inputLayer = try PocketTtsStatefulModel.stepInputLayer(modelURL: url)
        guard inputLayer.inputs == PocketTtsConstants.latentDim, inputLayer.outputs == PocketTtsConstants.embeddingDim else {
            throw PocketTTSError.processingFailed("Stateful FlowLM input layer is \(inputLayer.outputs)x\(inputLayer.inputs)")
        }
    }

    func makeState() -> MLState { model.makeState() }

    private let spareLock = NSLock()
    private var spare: [MLState] = []

    /// A state for one sentence: one a finished sentence gave back when there is one, else a new one.
    func sentenceState() -> MLState {
        spareLock.lock()
        defer { spareLock.unlock() }
        return spare.popLast() ?? model.makeState()
    }

    func giveBack(_ state: MLState) {
        spareLock.lock()
        spare.append(state)
        spareLock.unlock()
    }
}

/// One KV cache: the `MLState` plus the next free slot. A class, so the cached voice state and the copies made
/// from it are distinct objects the generator mutates in place.
@available(iOS 18.0, macOS 15.0, *)
final class StatefulKV: @unchecked Sendable {
    let state: MLState
    var position: Int
    /// The input of a generation step, made at the sentence's first step: the token goes in row 0, the other
    /// rows stay zero.
    private var stepInput: (cond: MLMultiArray, position: MLMultiArray, provider: MLDictionaryFeatureProvider)?
    /// Set on a sentence's copy: its state goes back to the model when the sentence is done.
    private var owner: StatefulFlowLM?
    init(state: MLState, position: Int) { self.state = state; self.position = position }
    deinit { owner?.giveBack(state) }

    func stepInputs() throws -> (cond: MLMultiArray, position: MLMultiArray, provider: MLDictionaryFeatureProvider) {
        if let stepInput { return stepInput }
        let cond = try MLMultiArray(
            shape: [1, NSNumber(value: PocketTtsStatefulPrefill.chunkTokens), NSNumber(value: PocketTtsConstants.embeddingDim)],
            dataType: .float32)
        cond.dataPointer.bindMemory(to: Float.self, capacity: cond.count).update(repeating: 0, count: cond.count)
        let position = try MLMultiArray(shape: [1], dataType: .int32)
        let made = (cond, position, try MLDictionaryFeatureProvider(dictionary: ["cond": cond, "position": position]))
        stepInput = made
        return made
    }

    /// A state for one sentence, holding a copy of the six caches (about 2 ms).
    func clone(using flow: StatefulFlowLM) throws -> StatefulKV {
        let copy = flow.sentenceState()
        var failure: String?
        for i in 0..<PocketTtsConstants.kvCacheLayers {
            state.withMultiArray(for: "cache\(i)") { src in
                copy.withMultiArray(for: "cache\(i)") { dst in
                    guard src.dataType == dst.dataType, src.count == dst.count else { failure = "cache\(i) layout differs"; return }
                    src.withUnsafeBytes { s in dst.withUnsafeMutableBytes { d, _ in d.copyMemory(from: s) } }
                }
            }
        }
        let sentence = StatefulKV(state: copy, position: position)
        sentence.owner = flow
        guard failure == nil else { throw PocketTTSError.processingFailed("Stateful KV clone failed: \(failure!)") }
        return sentence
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

    /// Whether the cache still has room for one more generation step (a step writes 16 slots, like any chunk).
    static func statefulHasRoom(_ state: KVCacheState) -> Bool {
        guard #available(iOS 18.0, macOS 15.0, *), let kv = state.stateful as? StatefulKV else { return true }
        return PocketTtsStatefulPrefill.fits(.init(start: 0, count: 1, position: kv.position), capacity: PocketTtsConstants.kvCacheMaxLen)
    }

    /// One generation step: the previous latent (NaN = BOS) in, the transformer output and EOS logit out. The
    /// step's own K/V is written into the state at `position`, which then advances by one.
    static func runStatefulStep(
        sequence: MLMultiArray, bosEmb: MLMultiArray, state: KVCacheState, flow: PocketTtsStatefulBox
    ) async throws -> (transformerOut: MLMultiArray, eosLogit: Float) {
        guard #available(iOS 18.0, macOS 15.0, *), let flow = flow as? StatefulFlowLM,
            let kv = state.stateful as? StatefulKV
        else { throw unsupported() }
        let dim = PocketTtsConstants.embeddingDim
        let latentDim = PocketTtsConstants.latentDim
        guard sequence.dataType == .float32, sequence.count == latentDim, bosEmb.dataType == .float32, bosEmb.count == latentDim else {
            throw PocketTTSError.processingFailed("Stateful step input has the wrong layout")
        }
        let input = try kv.stepInputs()
        flow.inputLayer.apply(
            latent: sequence.dataPointer.bindMemory(to: Float.self, capacity: latentDim),
            bos: bosEmb.dataPointer.bindMemory(to: Float.self, capacity: latentDim),
            into: input.cond.dataPointer.bindMemory(to: Float.self, capacity: dim))
        input.position[0] = NSNumber(value: kv.position)
        let output = try await flow.model.prediction(from: input.provider, using: kv.state, options: MLPredictionOptions())
        guard let x = output.featureValue(for: "x")?.multiArrayValue, x.dataType == .float32, x.count >= dim,
            let stride = x.strides.last?.intValue
        else {
            throw PocketTTSError.processingFailed("Missing stateful step transformer output")
        }
        guard let eos = output.featureValue(for: "is_eos")?.multiArrayValue else {
            throw PocketTTSError.processingFailed("Missing stateful step EOS logit")
        }
        // Row 0 of the 16 output rows is this step's output.
        let out = try MLMultiArray(shape: [1, 1, NSNumber(value: dim)], dataType: .float32)
        let src = x.dataPointer.bindMemory(to: Float.self, capacity: x.count)
        let dst = out.dataPointer.bindMemory(to: Float.self, capacity: dim)
        for i in 0..<dim { dst[i] = src[i * stride] }
        kv.position += 1
        return (out, eos[0].floatValue)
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
            _ = try await flow.model.prediction(from: input, using: kv.state, options: MLPredictionOptions())
            kv.position = chunk.position + chunk.count
        }
    }

    private static func unsupported() -> PocketTTSError {
        PocketTTSError.processingFailed("Stateful FlowLM is not available here")
    }
}
