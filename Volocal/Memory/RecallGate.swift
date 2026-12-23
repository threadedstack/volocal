import Foundation

/// Decides which search hits automatic recall puts in the prompt (context plan 4.10). No model call: a hit is used
/// when it is close enough to the user's words in meaning, or when the user refers back and the words themselves match.
enum RecallGate {
    enum Reason: String, Sendable {
        /// Cosine similarity to the utterance at or above `threshold`.
        case similar
        /// The utterance refers back and the hit is a full-text match.
        case reference
    }

    /// Cosine similarity (bge-small, query against stored turn) from which a hit is used. Calibrated in T03 against
    /// forty saved turns: of eighteen questions asked in other words about a saved fact, seventeen score 0.60 to 0.78
    /// against it; of twenty unrelated utterances, seventeen stay at 0.59 or below against everything saved
    /// (`docs/ai/evidence/T03/calibration.json`).
    static let threshold: Float = 0.6
    /// How many hits the search is asked for; the gate then keeps at most `RecallBlock.maxHits`.
    static let candidates = 8

    static let referencePhrases = ["remember", "last time", "did i tell you", "i told you", "i mentioned", "what was", "what were", "we talked about"]
    private static let questionStarts: Set<String> = [
        "what", "whats", "when", "where", "who", "whos", "which", "how", "why", "do", "does", "did", "is", "are", "was", "were",
        "can", "could", "would", "will", "have", "has", "should",
    ]

    /// Lowercased words of `text`, apostrophes dropped (`what's` -> `whats`).
    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// True when the utterance points at something said earlier: one of the reference phrases, or a question about
    /// "my …".
    static func refersBack(_ text: String) -> Bool {
        let w = words(text)
        guard !w.isEmpty else { return false }
        let joined = " " + w.joined(separator: " ") + " "
        if referencePhrases.contains(where: { joined.contains(" " + $0 + " ") }) { return true }
        let isQuestion = text.contains("?") || questionStarts.contains(w[0])
        return isQuestion && (w.contains("my") || w.contains("mine"))
    }

    static func reason(for hit: MemoryHit, refersBack: Bool, threshold: Float = RecallGate.threshold) -> Reason? {
        if let c = hit.cosine, c >= threshold { return .similar }
        if refersBack, hit.textRank != nil { return .reference }
        return nil
    }

    /// The hits to recall for `utterance`, best first, at most `limit`. Without vectors no hit has a cosine, so only
    /// the reference rule can pass.
    static func select(_ hits: [MemoryHit], utterance: String, limit: Int = RecallBlock.maxHits, threshold: Float = RecallGate.threshold) -> [MemoryHit] {
        let back = refersBack(utterance)
        return Array(hits.filter { reason(for: $0, refersBack: back, threshold: threshold) != nil }.prefix(limit))
    }
}
