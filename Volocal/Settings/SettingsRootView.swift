import SwiftUI

/// The settings drawer: a sheet over the face with a tab strip (Brain / Persona / Remote / Voice / Face). Dark,
/// like the face. Each tab's screen is its own view; tabs whose screens belong to later settings items show a
/// short description until those land.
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
                        Text(tab.title).font(.caption2.weight(on ? .semibold : .regular))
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
        case .voice: VoiceSettingsView()
        case .remote: RemoteSettingsView()
        case .face: FaceSettingsView()
        default: TabPlaceholder(tab: state.tab)
        }
    }
}

private struct TabPlaceholder: View {
    let tab: SettingsTab

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: tab.icon).font(.system(size: 34)).foregroundStyle(.white.opacity(0.6))
            Text(tab.title).font(.headline).foregroundStyle(.white)
            Text(tab.summary).font(.subheadline).foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.content.\(tab.rawValue)")
    }
}
