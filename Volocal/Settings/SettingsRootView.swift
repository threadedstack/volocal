import SwiftUI

/// The settings drawer: a sheet over the face with a tab strip (Brain / Persona / Rules / Remote / Voice / Face / Camera / Memory / Knowledge).
/// Dark, like the face. Each tab's screen is its own view.
struct SettingsRootView: View {
    @ObservedObject private var state = SettingsSheetState.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            tabStrip
            Divider().overlay(Color.white.opacity(0.12))
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            Text("Settings").font(.title3.weight(.semibold))
            Spacer()
            Button("Done") { state.close() }
                .fontWeight(.semibold)
                .harnessControl(id: "settings.done") { state.close() }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, 10)
        .harnessFrame("settings.header")
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ForEach(SettingsTab.allCases) { tab in
                let on = state.tab == tab
                Button { state.tab = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon).font(.system(size: 17))
                        Text(tab.title).font(.caption2.weight(on ? .semibold : .regular)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(on ? Color.white : Color.white.opacity(0.55))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(on ? Color.accentColor.opacity(0.35) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "settings.tab.\(tab.rawValue)") { state.tab = tab }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .harnessFrame("settings.tabs")
    }

    @ViewBuilder private var content: some View {
        switch state.tab {
        case .brain: BrainSettingsView()
        case .persona: PersonaListView()
        case .rules: RuleListView()
        case .voice: VoiceSettingsView()
        case .remote: RemoteSettingsView()
        case .face: FaceSettingsView()
        case .camera: CameraSettingsView()
        case .memory: MemorySettingsView()
        case .knowledge: KnowledgeSettingsView()
        }
    }
}
