import Foundation

/// The committed calibration the gate runs on (`docs/ai/evidence/T03/calibration.json`, copied into the app bundle): the embedding model
/// it was fitted with and the fitted cut. The cut is read from the file, never typed into the code.
struct RecallCalibration: Decodable, Equatable, Sendable {
    struct Embedder: Decodable, Equatable, Sendable { let id: String; let sha256: String }
    let embedder: Embedder
    /// Where the vectors the cut was fitted on came from: `mac` or `phone` (the calibration rows and queries from `embed_dump`).
    let vectors: String
    let depth: String
    let cut: Double
    /// The cut for topic phrases (context plan 4.13), fitted by `scripts/fixtures/topic-calibrate.py` on the calibration timeline with the phrase rows
    /// among the rows; a phrase is a few words, so its gap on an on-topic utterance is not on the scale of a stored turn's.
    var topicCut: Double?

    /// The cut a topic phrase has to reach.
    var phraseCut: Double { topicCut ?? cut }

    static func load(from data: Data) -> RecallCalibration? { try? JSONDecoder().decode(RecallCalibration.self, from: data) }

    static func load(bundle: Bundle = .main) -> RecallCalibration? {
        guard let url = bundle.url(forResource: "calibration", withExtension: "json"), let data = try? Data(contentsOf: url) else { return nil }
        return load(from: data)
    }

    /// The calibration of the shipped build.
    static let shipped = load()
}

/// Decides which stored rows automatic recall puts in the prompt (context plan 4.10). No model call. A row enters when
///  1. it is above the largest drop of the hub-corrected cosine and the gap after that drop reaches the fitted cut, or
///  2. the term-kind rule passes it (a query term it matches splits into several word pieces in the embedding model's vocabulary).
/// Both need the embedding model loaded; without it recall is skipped for the turn.
enum RecallGate {
    struct Decision: Equatable, Sendable {
        /// `(s(best) - s(first row after the drop)) / spread`; nil where the statistic does not exist.
        var gap: Double?
        /// The rows above the drop, best first (every one passes when `gap` reaches the cut).
        var aboveDrop: [Int64] = []
        var rows = 0
        var spread = 0.0
        /// Why the statistic does not exist: fewer than two rows, no spread (all rows alike), or fewer than two rows above the mean.
        var undefined: String?

        func passes(cut: Double) -> Bool { (gap ?? -.infinity) >= cut }
        func rowsAbove(cut: Double) -> [Int64] { passes(cut: cut) ? aboveDrop : [] }
    }

    /// The gap after the largest drop over `rows` (the stored rows searched; each with its cosine to the query in `score` and its hub mean in
    /// `hub`). The corrected score is `s = 2 cos - hq - hr` with `hq` the mean cosine of the query to the rows. The drop is looked for among the
    /// rows whose score is above the mean of all scores (a depth the data gives); the spread is the standard deviation of all scores.
    static func decide(_ rows: [TimelineStore.Candidate]) -> Decision {
        var d = Decision(rows: rows.count)
        guard rows.count >= 2 else { d.undefined = "fewer than two rows"; return d }
        let n = Double(rows.count)
        let hq = rows.reduce(0) { $0 + $1.score } / n
        let scored = rows.map { (seq: $0.seq, s: 2 * $0.score - hq - $0.hub) }
        let mean = scored.reduce(0) { $0 + $1.s } / n
        let variance = scored.reduce(0) { $0 + ($1.s - mean) * ($1.s - mean) } / n
        d.spread = variance.squareRoot()
        guard d.spread > 0 else { d.undefined = "no spread: every row scores alike"; return d }
        let above = scored.filter { $0.s > mean }.sorted { $0.s != $1.s ? $0.s > $1.s : $0.seq > $1.seq }
        guard above.count >= 2 else { d.undefined = "fewer than two rows above the mean"; return d }
        var at = 0, widest = -Double.infinity
        for i in 0..<(above.count - 1) {
            let drop = above[i].s - above[i + 1].s
            if drop > widest { widest = drop; at = i }
        }
        d.gap = (above[0].s - above[at + 1].s) / d.spread
        d.aboveDrop = above[0...at].map(\.seq)
        return d
    }
}
