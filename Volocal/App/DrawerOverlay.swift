import SwiftUI

/// The minimal drawer over the face: mic toggle, local/remote/fallback chip, Settings, transcript and metrics
/// toggles. Shown by a tap on the face; the face stays visible and tappable above it.
struct DrawerOverlay: View {
    @EnvironmentObject var pipeline: VoicePipeline
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var route = RouteStatus.shared
    @ObservedObject private var persona = PersonaSheetState.shared
    @State private var state: PipelineState = .idle

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Button { pipeline.toggleListening() } label: {
                    Image(systemName: micIcon)
                        .font(.system(size: 24))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(micColor, in: Circle())
                }
                .harnessControl(id: "drawer.mic") { pipeline.toggleListening() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(state.label).font(.subheadline)
                    Text(route.chipLabel(mode: settings.llm.mode))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(chipColor.opacity(0.25), in: Capsule())
                        .accessibilityIdentifier("drawer.chip")
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                Button { settings.face.transcript.toggle() } label: {
                    tile("text.bubble", "Transcript", on: settings.face.transcript)
                }
                .harnessControl(id: "drawer.transcript") { settings.face.transcript.toggle() }
                Button { settings.face.metricsOverlay.toggle() } label: {
                    tile("gauge.with.dots.needle.33percent", "Metrics", on: settings.face.metricsOverlay)
                }
                .harnessControl(id: "drawer.metrics") { settings.face.metricsOverlay.toggle() }
                Button { pipeline.resetChat() } label: { tile("arrow.counterclockwise", "Reset chat", on: false) }
                    .harnessControl(id: "drawer.reset") { pipeline.resetChat() }
                Button { persona.isPresented = true } label: { tile("gearshape", "Settings", on: false) }
                    .harnessControl(id: "drawer.settings") { persona.isPresented = true }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .transition(.opacity)
        .onReceive(pipeline.$state) { state = $0 }
    }

    private func tile(_ icon: String, _ title: String, on: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.title3)
            Text(title).font(.caption2)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: 52)
        .background(on ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    private var chipColor: Color {
        switch route.kind {
        case .ok: return .green
        case .fallback: return .yellow
        case .unavailable: return .red
        }
    }

    private var micColor: Color {
        switch state {
        case .idle: return .blue
        case .listening: return .red
        case .processing: return .orange
        case .speaking: return .green
        case .interrupted: return .gray
        }
    }

    private var micIcon: String {
        switch state {
        case .idle, .listening: return "mic.fill"
        case .processing: return "brain"
        case .speaking: return "speaker.wave.2.fill"
        case .interrupted: return "exclamationmark.triangle.fill"
        }
    }
}
