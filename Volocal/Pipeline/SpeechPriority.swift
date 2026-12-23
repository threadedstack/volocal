import Foundation

/// Scheduling rules that keep speech flowing when synthesis is not faster than real time (a warm phone).
///
/// Why: the LLM decodes far faster than speech is spoken, and its decode steps compete with CoreML synthesis for the
/// SoC. So the LLM decodes while synthesis has nothing to do (the first sentence, and each time the text runs out) and
/// whenever enough audio is queued to cover its decode steps; otherwise it waits for synthesis.
enum SpeechPriority {
    /// Queued audio (playback seconds) that covers LLM work done while synthesis is idle.
    static let comfortLead = 6.0
    /// Upper bound for one yield (a stuck synthesis can never freeze the LLM).
    static let maxYieldSeconds = 20.0
    static let pollMs = 40

    /// True when the LLM must pause before decoding the next token: synthesis has a sentence in work or waiting and
    /// the audio queued is short. Decoding and synthesis slow each other down far more than they gain by overlapping
    /// (measured on the iPhone 13 Pro Max: 15 -> 3.5 tokens/s and 1.3 -> 0.8x real time), so they take turns.
    static func llmShouldYield(speechHasWork: Bool, leadSeconds: Double) -> Bool {
        speechHasWork && leadSeconds < comfortLead
    }

    /// Waits while `shouldYield()` holds (polling), at most `maxYieldSeconds`. Returns the seconds waited.
    @MainActor
    static func waitWhileBehind(pollMs: Int = SpeechPriority.pollMs, maxSeconds: Double = SpeechPriority.maxYieldSeconds,
                                shouldYield: @MainActor () -> Bool) async -> Double {
        guard shouldYield() else { return 0 }
        let start = CFAbsoluteTimeGetCurrent()
        while shouldYield(), !Task.isCancelled, CFAbsoluteTimeGetCurrent() - start < maxSeconds {
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// Whole-reply start gate for a reply that is synthesized after it was decoded (`.serious`): the queued audio playback
    /// waits for, `A_rem * max(S - 1, 0) + n_rem * c`. S = 1 / the synthesis rate, taken at most 0.9 audio seconds per second
    /// (measured sentence rates swing 0.88-1.4 around the average, and a pause appears when a slow stretch meets a thin lead),
    /// c = 0.25 s per sentence start. `chars` / `segments`: what is still queued.
    static func startGate(chars: Int, secondsPerChar: Double, rateIdle: Double, segments: Int, minimum: Double, maximum: Double) -> Double {
        let s = 1 / min(max(rateIdle, 0.2), 0.9)
        let gate = Double(chars) * secondsPerChar * max(s - 1, 0) + Double(segments) * 0.25
        return min(max(gate, minimum), maximum)
    }

    /// A pre-decode (the frames decoded while the user speaks) is only started when it will probably be done by the end of the
    /// utterance: `tokens` at the measured prefill speed must fit `budgetSeconds`. Unknown speed (0) starts it.
    static func preDecodeFits(tokens: Int, prefillTokensPerSecond: Double, budgetSeconds: Double = 3.0) -> Bool {
        prefillTokensPerSecond <= 0 || Double(tokens) / prefillTokensPerSecond <= budgetSeconds
    }

    /// Longest text (characters) one synthesis call should get. Synthesis slower than real time makes every call
    /// start with a rebuffer of about `audio * (1/rate - 1)`; short calls keep each such pause short and place it at a
    /// clause boundary. nil = leave sentences whole (synthesis comfortably faster than real time).
    static func clauseLimit(rateIdle: Double, serialize: Bool) -> Int? {
        if serialize || rateIdle < 1.15 { return 80 }
        return nil
    }
}
