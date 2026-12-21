import Foundation

/// F03: what the face is doing, as a phase layered over the mood (the mood is never changed by a phase).
/// `interrupted` is the single fast blink after a cut-off turn (<= 180 ms, then back to listening); `sleepy` is the
/// long-idle droop.
enum PipelinePhase: String, CaseIterable, Sendable {
    case idle, listening, thinking, speaking, interrupted, sleepy

    /// Lane in the controller's phase weight vector.
    var lane: Int {
        switch self {
        case .idle: return 0
        case .listening: return 1
        case .thinking: return 2
        case .speaking: return 3
        case .interrupted: return 4
        case .sleepy: return 5
        }
    }

    /// The phase the pipeline state maps to. The pipeline's `.interrupted` (audio session down) shows as listening:
    /// the face's own interrupted blink is triggered by `VoicePipeline.interruptEvents`.
    init(_ s: PipelineState) {
        switch s {
        case .idle: self = .idle
        case .listening, .interrupted: self = .listening
        case .processing: self = .thinking
        case .speaking: self = .speaking
        }
    }

    /// Word -> phase for the harness (`set_phase`), accepting `processing` as `thinking`.
    init?(word: String) {
        let w = word.lowercased()
        if let p = PipelinePhase(rawValue: w) { self = p } else if w == "processing" { self = .thinking } else { return nil }
    }
}
