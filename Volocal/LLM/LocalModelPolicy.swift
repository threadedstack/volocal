import Foundation

/// When the phone holds a local chat model (spec K): perception mode loads none and no vision projector, ever; every other mode loads
/// the selected model as before. Pure decisions, so tests pin them without a model.
enum LocalModelPolicy {
    /// Whether a load request is carried out in `mode`.
    static func shouldLoad(mode: LLMMode) -> Bool { mode != .perception }

    enum ModeChange: Equatable { case none, unload, load }

    /// What a change of the LLM mode from `from` to `mode` does to the local model. `holdsModel`: a model is loaded, parked for the background,
    /// or being loaded. `wanted`: a model was selected (and its load skipped or done) so there is one to load.
    static func onModeChange(from: LLMMode, to mode: LLMMode, holdsModel: Bool, wanted: Bool) -> ModeChange {
        if !shouldLoad(mode: mode) { return holdsModel ? .unload : .none }
        return from == .perception && !holdsModel && wanted ? .load : .none
    }
}
