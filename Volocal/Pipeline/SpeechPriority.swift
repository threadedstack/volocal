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

    /// Queued audio (playback seconds) below which text released now is heard only after the player ran dry: a segment
    /// is audible 0.16-0.25 s after its text is released (measured on the iPhone 13 Pro Max), and the rule is looked
    /// at once per token.
    static let dryLead = 0.5

    /// True when the player is about to fall silent in the middle of a reply: nothing is in synthesis or waiting for
    /// it and the audio queued is nearly played. The sentence being written is then spoken from its first clause on
    /// (`SentenceBuffer.speechRunsDry`), as the reply's first sentence is.
    static func speechRunsDry(speechHasWork: Bool, leadSeconds: Double) -> Bool {
        !speechHasWork && leadSeconds < dryLead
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

    /// Longest text (characters) one synthesis call should get. Synthesis slower than real time makes every call
    /// start with a rebuffer of about `audio * (1/rate - 1)`; short calls keep each such pause short and place it at a
    /// clause boundary. nil = leave sentences whole (synthesis comfortably faster than real time).
    static func clauseLimit(rateIdle: Double) -> Int? {
        if rateIdle < 1.15 { return 80 }
        return nil
    }
}
