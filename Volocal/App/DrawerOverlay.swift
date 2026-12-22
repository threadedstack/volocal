import SwiftUI

/// The minimal drawer over the face: mic toggle, local/remote/fallback chip, Settings, transcript and metrics
/// toggles. Shown by a tap on the face; the face stays visible and tappable above it.
struct DrawerOverlay: View {
    @EnvironmentObject var pipeline: VoicePipeline
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var route = RouteStatus.shared
    @ObservedObject private var models = ModelSelector.shared
    @State private var state: PipelineState = .idle
    @State private var netLabel = NetworkGate.shared.label
    /// F08: nil in portrait (a bar along the bottom); in landscape the room beside the face (a panel on the
    /// trailing side, the tiles 2 x 2).
    var sides: FaceSides?

    var body: some View {
        let landscape = sides != nil
        // The panel is as tall as its content; when that is more than the screen (a long model notice in
        // landscape) the content scrolls.
        ScrollView {
            panel(columns: landscape ? 2 : 4).padding(16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: sides.map { $0.height - 16 } ?? .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .frame(maxWidth: sides.map { min(270, $0.trailing) } ?? .infinity)
        .harnessFrame("drawer")
        .padding(.horizontal, landscape ? 0 : 16)
        .padding(.trailing, landscape ? 8 : 0)
        .padding(.bottom, landscape ? 0 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: landscape ? .trailing : .bottom)
        .transition(.opacity)
        .onReceive(pipeline.$state) { state = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NetworkGate.didChange)) { _ in netLabel = NetworkGate.shared.label }
    }

    private func panel(columns: Int) -> some View {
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
                    Text(netLabel)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .accessibilityIdentifier("drawer.network")
                }
                Spacer(minLength: 0)
            }
            modelRow
            ColumnGrid(columns: columns, spacing: 10) {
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
                Button { SettingsSheetState.shared.open() } label: { tile("gearshape", "Settings", on: false) }
                    .harnessControl(id: "drawer.settings") { SettingsSheetState.shared.open() }
            }
        }
    }

    /// D06: the active model and its load state; a failed load shows the reason with a Retry action.
    private var modelRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: models.isSwitching ? "arrow.triangle.2.circlepath" : "cpu").font(.caption)
                Text(modelLine).font(.caption).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("drawer.model")
                Spacer(minLength: 0)
                if models.failure != nil {
                    Button { Task { await models.retry() } } label: {
                        Text("Retry").font(.caption.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.35), in: Capsule())
                    }
                    .harnessControl(id: "drawer.model.retry") { Task { await models.retry() } }
                }
            }
            if let n = models.notice {
                Text(n).font(.caption2).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("drawer.model.notice")
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var modelLine: String {
        switch models.loadState {
        case .unloading: return "Unloading model..."
        case .loading(let id): return "Loading \(id)..."
        case .ready(let id): return id
        case .failed(let r): return "Failed: \(r)"
        case .idle: return settings.activeModelID.isEmpty ? "No model loaded" : "\(settings.activeModelID) (parked)"
        }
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
        case .thinking: return .cyan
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
