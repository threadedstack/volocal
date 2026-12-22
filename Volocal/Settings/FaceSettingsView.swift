import SwiftUI

/// The accent colours offered as one-tap presets (`id` is the harness id suffix). The first is the default.
struct AccentPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let hex: String

    static let all: [AccentPreset] = [
        AccentPreset(id: "cyan", name: "Cyan", hex: "#4FC3F7"),
        AccentPreset(id: "white", name: "White", hex: "#FFFFFF"),
        AccentPreset(id: "pink", name: "Pink", hex: "#FF4488"),
        AccentPreset(id: "green", name: "Green", hex: "#66E08A"),
        AccentPreset(id: "amber", name: "Amber", hex: "#FFB84D"),
        AccentPreset(id: "violet", name: "Violet", hex: "#B388FF"),
        AccentPreset(id: "red", name: "Red", hex: "#FF5252"),
    ]
}

/// The sleep-after choices (seconds; 0 = never). Other values set through `set_setting` show as "Custom".
enum SleepChoice {
    static let options: [(id: String, label: String, seconds: Int)] = [
        ("off", "Off", 0), ("30", "30 s", 30), ("60", "1 min", 60), ("120", "2 min", 120), ("300", "5 min", 300), ("600", "10 min", 600),
    ]
}

/// S06: the Face tab. Accent colour (presets + hex), the mood gallery, idle behaviour (micro-motion, sleep after),
/// and the transcript / metrics overlays. Every control writes `SettingsStore.face`, which the face already follows.
struct FaceSettingsView: View {
    @ObservedObject private var store: SettingsStore
    @State private var hexDraft: String
    @State private var hexError = false

    init(store: SettingsStore = .shared) {
        self.store = store
        _hexDraft = State(initialValue: store.face.accentHex)
    }

    private var hexBinding: Binding<String> {
        Binding(get: { hexDraft }, set: { setHex($0) })
    }

    /// Typing keeps the draft; a complete valid colour (with or without `#`) is applied at once.
    private func setHex(_ raw: String) {
        hexDraft = raw
        var s = raw.trimmingCharacters(in: .whitespaces)
        if !s.hasPrefix("#") { s = "#" + s }
        if SettingsStore.isValidHex(s) {
            hexError = false
            store.face.accentHex = s.uppercased()
        } else {
            hexError = !raw.isEmpty
        }
    }

    private func choose(_ preset: AccentPreset) {
        hexDraft = preset.hex
        hexError = false
        store.face.accentHex = preset.hex
    }

    private var accentColor: Color {
        let c = FaceController.parse(store.face.accentHex)
        return Color(red: Double(c.r), green: Double(c.g), blue: Double(c.b))
    }

    var body: some View {
        List {
            Section {
                orientationRow
            } header: {
                Text("Orientation")
            } footer: {
                Text(Self.orientationCaption).harnessFrame("face.orientation.caption")
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section("Overlays") {
                Toggle("Transcript", isOn: Binding(get: { store.face.transcript }, set: { store.face.transcript = $0 }))
                    .harnessControl(id: "face.overlay.transcript") { store.face.transcript.toggle() }
                Toggle("Metrics bar", isOn: Binding(get: { store.face.metricsOverlay }, set: { store.face.metricsOverlay = $0 }))
                    .harnessControl(id: "face.overlay.metrics") { store.face.metricsOverlay.toggle() }
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section("Accent colour") {
                HStack(spacing: 10) {
                    ForEach(AccentPreset.all) { p in swatch(p) }
                }
                .padding(.vertical, 4)
                HStack {
                    Circle().fill(accentColor).frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Color.white.opacity(0.4), lineWidth: 1))
                    TextField("#4FC3F7", text: hexBinding)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .font(.body.monospaced())
                        .harnessControl(id: "face.accentHex", text: hexBinding)
                }
                if hexError {
                    Text("Use a colour like #FF4488.").font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("face.accentError")
                }
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section("Mood gallery") {
                Button { MoodGalleryState.shared.presentFromSettings() } label: {
                    HStack { Label("Browse every mood", systemImage: "face.smiling"); Spacer(); Image(systemName: "chevron.right").font(.footnote) }
                }
                .harnessControl(id: "settings.face.openGallery") { MoodGalleryState.shared.presentFromSettings() }
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                Toggle("Micro-motion", isOn: Binding(get: { store.face.idleMotion }, set: { store.face.idleMotion = $0 }))
                    .harnessControl(id: "face.idleMotion") { store.face.idleMotion.toggle() }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fall asleep after")
                    sleepRow
                }
            } header: {
                Text("Idle behaviour")
            } footer: {
                Text("Micro-motion is the gaze drift, breathing and quick glances. The face falls asleep after this long without sound; any voice or touch wakes it.")
            }
            .listRowBackground(Color.white.opacity(0.06))
        }
        // Compact spacing keeps every control on one portrait screen.
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .foregroundStyle(.white)
        .onChange(of: store.face.accentHex) { _, new in
            // Follow a change made elsewhere (harness `set_setting`) unless the field holds an equal colour being edited.
            if hexDraft.uppercased() != new, "#" + hexDraft.uppercased() != new { hexDraft = new; hexError = false }
        }
        .accessibilityIdentifier("settings.content.face")
    }

    @ViewBuilder private func swatch(_ p: AccentPreset) -> some View {
        let c = FaceController.parse(p.hex)
        let on = store.face.accentHex == p.hex
        Button { choose(p) } label: {
            Circle().fill(Color(red: Double(c.r), green: Double(c.g), blue: Double(c.b)))
                .frame(width: 30, height: 30)
                .overlay(Circle().stroke(Color.white, lineWidth: on ? 3 : 0).padding(-3))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(p.name)
        .accessibilityAddTraits(on ? .isSelected : [])
        .harnessControl(id: "face.accent.\(p.id)") { choose(p) }
    }

    static let orientationCaption = "Auto follows how the phone is held. Portrait and Landscape hold the whole app that way. After switching back to Auto the screen stays as it is until the phone is turned."

    private var orientationRow: some View {
        let current = store.face.orientation
        return HStack(spacing: 6) {
            ForEach(OrientationLock.allCases, id: \.self) { o in
                let on = current == o
                Button { store.face.orientation = o } label: {
                    Text(o.rawValue.capitalized).font(.footnote.weight(on ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(on ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "face.orientation.\(o.rawValue)") { store.face.orientation = o }
            }
        }
    }

    private var sleepRow: some View {
        let current = store.face.sleepAfterSec
        return HStack(spacing: 6) {
            ForEach(SleepChoice.options, id: \.id) { o in
                let on = current == o.seconds
                Button { store.face.sleepAfterSec = o.seconds } label: {
                    Text(o.label).font(.footnote.weight(on ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(on ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "face.sleep.\(o.id)") { store.face.sleepAfterSec = o.seconds }
            }
        }
    }
}
