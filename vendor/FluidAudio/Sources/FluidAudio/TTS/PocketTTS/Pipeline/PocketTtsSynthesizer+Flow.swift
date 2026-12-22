@preconcurrency import CoreML
import Foundation

extension PocketTtsSynthesizer {

    /// Run the flow decoder using Euler integration (LSD steps).
    ///
    /// Converts the 1024-d transformer hidden state into a 32-d audio latent code.
    /// Flow matching works by starting from random Gaussian noise and iteratively
    /// moving it toward a valid audio code over `numSteps` Euler steps. The
    /// transformer output guides each step by predicting a velocity field.
    static func flowDecode(
        transformerOut: MLMultiArray,
        numSteps: Int,
        temperature: Float,
        model: MLModel,
        rng: inout some RandomNumberGenerator
    ) async throws -> [Float] {
        let latentDim = PocketTtsConstants.latentDim
        let dt: Float = 1.0 / Float(numSteps)

        // Initialize latent with scaled random noise.
        // sqrt(temperature) because variance scales quadratically with the multiplier.
        var latent = [Float](repeating: 0, count: latentDim)
        let scale = sqrtf(temperature)
        for i in 0..<latentDim {
            latent[i] = Float.gaussianRandom(using: &rng) * scale
        }

        // Flatten transformer_out from [1, 1, 1024] to [1, 1024]
        let transformerFlat = try reshapeToFlat(transformerOut, dim: PocketTtsConstants.transformerDim)

        // Volocal: the 8 steps share one set of input arrays (latent, s, t) and one feature provider, rewritten in
        // place between predictions (CoreML reads them synchronously inside `prediction`), instead of 4 arrays and a
        // provider per step.
        let latentArray = try MLMultiArray(
            shape: [1, NSNumber(value: latentDim)], dataType: .float32)
        let sArray = try MLMultiArray(shape: [1, 1], dataType: .float32)
        let tArray = try MLMultiArray(shape: [1, 1], dataType: .float32)
        let latentPtr = latentArray.dataPointer.bindMemory(to: Float.self, capacity: latentDim)
        let sPtr = sArray.dataPointer.bindMemory(to: Float.self, capacity: 1)
        let tPtr = tArray.dataPointer.bindMemory(to: Float.self, capacity: 1)
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "transformer_out": transformerFlat,
            "latent": latentArray,
            "s": sArray,
            "t": tArray,
        ])
        var velocityName: String?

        // Euler integration: `numSteps` steps from t=0 to t=1
        for step in 0..<numSteps {
            latent.withUnsafeBufferPointer { latentPtr.update(from: $0.baseAddress!, count: latentDim) }
            sPtr[0] = Float(step) * dt
            tPtr[0] = Float(step + 1) * dt

            let output = try await model.compatPrediction(from: input, options: MLPredictionOptions())

            // Extract velocity — take the first (and likely only) output
            if velocityName == nil { velocityName = output.featureNames.first }
            guard let name = velocityName, let velocityArray = output.featureValue(for: name)?.multiArrayValue else {
                throw PocketTTSError.processingFailed("Missing flow decoder velocity output")
            }
            let velocityPtr = velocityArray.dataPointer.bindMemory(to: Float.self, capacity: latentDim)

            // Euler step: latent += velocity * dt
            for i in 0..<latentDim {
                latent[i] += velocityPtr[i] * dt
            }
        }

        return latent
    }

    // MARK: - Private

    /// Reshape a [1, 1, D] MLMultiArray to [1, D].
    private static func reshapeToFlat(_ array: MLMultiArray, dim: Int) throws -> MLMultiArray {
        let flat = try MLMultiArray(shape: [1, NSNumber(value: dim)], dataType: .float32)
        let srcPtr = array.dataPointer.bindMemory(to: Float.self, capacity: dim)
        let dstPtr = flat.dataPointer.bindMemory(to: Float.self, capacity: dim)
        dstPtr.update(from: srcPtr, count: dim)
        return flat
    }
}

// MARK: - Seeded Random

/// Simple seeded random number generator (xoshiro256**).
///
/// Provides reproducible random sequences when a seed is set,
/// and falls back to system entropy when unseeded.
struct SeededRNG: RandomNumberGenerator {
    private var state: (UInt64, UInt64, UInt64, UInt64)

    init(seed: UInt64) {
        // SplitMix64 to expand seed into 4-part state
        var s = seed
        func next() -> UInt64 {
            s &+= 0x9E37_79B9_7F4A_7C15
            var z = s
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        state = (next(), next(), next(), next())
    }

    mutating func next() -> UInt64 {
        let result = rotl(state.1 &* 5, 7) &* 9
        let t = state.1 << 17
        state.2 ^= state.0
        state.3 ^= state.1
        state.1 ^= state.2
        state.0 ^= state.3
        state.2 ^= t
        state.3 = rotl(state.3, 45)
        return result
    }

    private func rotl(_ x: UInt64, _ k: Int) -> UInt64 {
        (x << k) | (x >> (64 - k))
    }
}

extension Float {
    /// Generate a single sample from the standard normal distribution (Box-Muller transform).
    static func gaussianRandom(using rng: inout some RandomNumberGenerator) -> Float {
        let u1 = Float.random(in: Float.leastNonzeroMagnitude...1.0, using: &rng)
        let u2 = Float.random(in: 0.0...1.0, using: &rng)
        return sqrtf(-2.0 * logf(u1)) * cosf(2.0 * .pi * u2)
    }
}
