import Foundation

/// The tabs of the settings drawer, in display order. `rawValue` is the harness id (`open_settings{tab}`,
/// `state.ui.settingsTab`) and the suffix of the control id `settings.tab.<rawValue>`.
enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case brain, persona, rules, remote, voice, face, camera, memory, knowledge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .brain: return "Brain"
        case .persona: return "Persona"
        case .rules: return "Rules"
        case .remote: return "Remote"
        case .voice: return "Voice"
        case .face: return "Face"
        case .camera: return "Camera"
        case .memory: return "Memory"
        case .knowledge: return "Knowledge"
        }
    }

    var icon: String {
        switch self {
        case .brain: return "brain"
        case .persona: return "person.crop.circle"
        case .rules: return "list.bullet.rectangle"
        case .remote: return "network"
        case .voice: return "waveform"
        case .face: return "face.smiling"
        case .camera: return "camera"
        case .memory: return "clock.arrow.circlepath"
        case .knowledge: return "books.vertical"
        }
    }

    /// What lives on the tab (shown by the tabs whose screens land in later settings items).
    var summary: String {
        switch self {
        case .brain: return "Mode, local models, sampling and chat template."
        case .persona: return "Personas and their system prompts."
        case .rules: return "Rules the model follows in every reply."
        case .remote: return "Remote LLM endpoint, model and API key."
        case .voice: return "Speech-to-text, text-to-speech and barge-in."
        case .face: return "Mood, expression and overlay settings."
        case .camera: return "Camera mode, which camera, frame interval and permission."
        case .memory: return "The saved conversation and Erase memory."
        case .knowledge: return "Brave key, offline knowledge packs and credits."
        }
    }

    init?(word: String) { self.init(rawValue: word.lowercased()) }
}

/// Presentation state of the settings sheet. The drawer's Settings button, the harness `open_settings` and the
/// sheet's Done button all go through here.
@MainActor
final class SettingsSheetState: ObservableObject {
    static let shared = SettingsSheetState()
    @Published var isPresented = false
    @Published var tab: SettingsTab = .brain

    func open(_ tab: SettingsTab? = nil) {
        if let tab { self.tab = tab }
        if tab == .brain { BrainSettingsModel.shared.page = .main }
        isPresented = true
        VLog.logger("ui").info("[ui] settings open tab=\(self.tab.rawValue)")
    }

    func close() {
        isPresented = false
        PersonaSheetState.shared.editing = nil
        RuleSheetState.shared.route = nil
        BrainSettingsModel.shared.page = .main
        VLog.logger("ui").info("[ui] settings closed")
    }
}
