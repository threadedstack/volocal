import Foundation

/// Whether the model is allowed to emit a reasoning block this turn (per model, per user setting).
enum ThinkingMode: String, Codable, Sendable, CaseIterable {
    case off, on
}

/// How a template family expresses "thinking off" (A04). Replaces the old hard-coded prefill in `LLMManager`.
enum ThinkingPolicy: Equatable, Codable, Sendable {
    /// The model has no reasoning block (or the template never produces one).
    case none
    /// Qwen3 family: when off, the assistant turn is opened with an EMPTY think block.
    case prefillEmptyBlock
    /// Jinja templates (A04b): the chat template takes this boolean kwarg (e.g. `enable_thinking`).
    case templateKwarg(String)

    /// Exact Qwen empty think block (two newlines inside, two after).
    static let emptyThinkBlock = "<think>\n\n</think>\n\n"

    /// Text appended right after the assistant header when a generation prompt is added.
    func generationPrefill(_ mode: ThinkingMode) -> String {
        if case .prefillEmptyBlock = self, mode == .off { return Self.emptyThinkBlock }
        return ""
    }
}
