import Foundation

/// Decides which search hits automatic recall puts in the prompt (context plan 4.10). No model call. Relevance is
/// decided on each branch's raw score, not on the fused rank, and the branches are joined by union: a hit enters when
/// its cosine similarity to the query is at or above the cosine threshold, or its text score is at or above the text
/// threshold. Without vectors (no search model yet, or a row with no vector) only the text threshold can pass a hit.
enum RecallGate {
    enum Reason: String, Sendable {
        /// Cosine similarity to the utterance at or above `cosineThreshold`.
        case similar
        /// Text score (`-bm25 / matched terms`) at or above `textThreshold`.
        case text
    }

    /// The embedding model the two thresholds below were measured with. A different model id needs a new calibration.
    static let calibratedEmbedder = EmbedderModel.modelID
    /// Cosine similarity (bge-small, query against a stored turn) from which a hit is used, and the text score from
    /// which a hit is used. Both are the cuts that best separate the saved turns a question is about from the best score
    /// an unrelated utterance gets (`docs/ai/evidence/T03/calibration.json`, made by `scripts/fixtures/recall-calibrate.py`).
    /// They are measured relevance cuts, not size limits.
    static let cosineThreshold: Float = 0.596
    static let textThreshold: Double = 3.064

    static func reason(cosine: Float?, textScore: Double?,
                       cosineThreshold: Float = RecallGate.cosineThreshold, textThreshold: Double = RecallGate.textThreshold) -> Reason? {
        if let cosine, cosine >= cosineThreshold { return .similar }
        if let textScore, textScore >= textThreshold { return .text }
        return nil
    }

    static func reason(for hit: MemoryHit) -> Reason? { reason(cosine: hit.cosine, textScore: hit.textScore) }

    /// The gate as the search takes it.
    static func passes(_ cosine: Float?, _ textScore: Double?) -> Bool { reason(cosine: cosine, textScore: textScore) != nil }

    /// The hits that pass, in the order given.
    static func select(_ hits: [MemoryHit]) -> [MemoryHit] { hits.filter { reason(for: $0) != nil } }
}
