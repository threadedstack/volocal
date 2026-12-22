import SwiftUI

/// F07: state of the mood gallery. One shared instance: the root presents it full-screen (`open_gallery`), the
/// Settings > Face tab (S06) links to the same view. The preview face is the gallery's own `FaceController`, so
/// browsing moods never moves the live face or the thermal governor's sleepy flag.
@MainActor
final class MoodGalleryState: ObservableObject {
    static let shared = MoodGalleryState()

    @Published var isPresented = false
    @Published private(set) var selected: Mood = .neutral
    @Published private(set) var intensity = 2
    @Published private(set) var playing = false

    let preview: FaceController = {
        let h = FaceController()
        h.drivesGovernor = false; h.sleepAfter = 0
        return h
    }()
    private var playTask: Task<Void, Never>?

    /// Seconds each mood is shown during "Play all".
    static let playDwell: Double = 1.5
    /// The order "Play all" walks: every canonical mood once, then it loops.
    static var playOrder: [Mood] { Mood.allCases }

    func present() {
        isPresented = true
        preview.apply(mood: selected, intensity: intensity)
        VLog.logger("ui").info("[gallery] open")
    }

    /// Settings > Face > Mood gallery: the gallery is a full-screen cover on the root, so the settings sheet closes
    /// first and the cover presents once the sheet has gone (a cover cannot present under a sheet).
    func presentFromSettings() {
        SettingsSheetState.shared.close()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.present()
        }
    }

    func dismiss() {
        stopPlaying()
        isPresented = false
        VLog.logger("ui").info("[gallery] closed")
    }

    func select(_ mood: Mood) {
        selected = mood
        preview.apply(mood: mood, intensity: intensity)
    }

    func setIntensity(_ n: Int) {
        intensity = min(max(n, 1), 3)
        preview.apply(mood: selected, intensity: intensity)
    }

    func togglePlaying() { playing ? stopPlaying() : startPlaying() }

    func startPlaying() {
        guard !playing else { return }
        playing = true
        playTask = Task { [weak self] in
            while !Task.isCancelled {
                for m in Self.playOrder {
                    guard let self, !Task.isCancelled else { return }
                    self.select(m)
                    try? await Task.sleep(nanoseconds: UInt64(Self.playDwell * 1_000_000_000))
                }
            }
        }
    }

    func stopPlaying() {
        playTask?.cancel()
        playTask = nil
        playing = false
    }
}

/// The mood gallery: a full-size preview of the selected mood with an intensity control, "Play all", and a grid
/// of every mood as a static mini face (drawn once, no timeline) at the chosen intensity.
struct MoodGalleryView: View {
    @ObservedObject private var gallery = MoodGalleryState.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        // F08: portrait stacks the preview over the grid; landscape (compact height) puts them side by side, the
        // preview as tall as the screen allows and the grid six tiles wide. The same views either way.
        let landscape = verticalSizeClass == .compact
        let panes = landscape ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) : AnyLayout(VStackLayout(spacing: 0))
        VStack(spacing: 0) {
            header
            panes {
                VStack(spacing: 0) {
                    RobotFaceView(holder: gallery.preview)
                        .aspectRatio(0.62, contentMode: .fit)
                        .frame(maxHeight: landscape ? .infinity : 250)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .harnessFrame("gallery.preview")
                        .padding(.top, 4)
                        .accessibilityIdentifier("gallery.preview")
                    Text(gallery.selected.rawValue.capitalized)
                        .font(.headline).foregroundStyle(.white)
                        .padding(.top, 8)
                        .accessibilityIdentifier("gallery.moodName")
                    intensityControl.padding(.vertical, 8)
                }
                .frame(maxWidth: landscape ? 220 : .infinity)
                ScrollView {
                    ColumnGrid(columns: landscape ? 6 : 4, spacing: 8) {
                        ForEach(Mood.allCases, id: \.self) { mood in
                            MoodTile(mood: mood, intensity: gallery.intensity, selected: gallery.selected == mood)
                        }
                    }
                    .padding(.horizontal, 12).padding(.bottom, 16)
                }
                .harnessFrame("gallery.grid")
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear { gallery.stopPlaying() }
    }

    private var header: some View {
        HStack {
            Text("Moods").font(.title3.weight(.semibold))
            Spacer()
            Button(gallery.playing ? "Stop" : "Play all") { gallery.togglePlaying() }
                .padding(.trailing, 14)
                .harnessControl(id: "gallery.playAll") { gallery.togglePlaying() }
            Button("Done") { gallery.dismiss() }
                .fontWeight(.semibold)
                .harnessControl(id: "gallery.done") { gallery.dismiss() }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
    }

    private var intensityControl: some View {
        HStack(spacing: 6) {
            ForEach(1...3, id: \.self) { n in
                let on = gallery.intensity == n
                Button { gallery.setIntensity(n) } label: {
                    Text("\(n)").font(.subheadline.weight(on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.white : Color.white.opacity(0.6))
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(on ? Color.accentColor.opacity(0.4) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "gallery.intensity.\(n)") { gallery.setIntensity(n) }
            }
        }
        .padding(.horizontal, 12)
        .harnessFrame("gallery.intensity")
    }
}

/// One mood as a static face. The Canvas has no timeline, so it draws when its inputs change, not per frame.
struct MoodTile: View {
    let mood: Mood
    let intensity: Int
    let selected: Bool
    @State private var scratch = FaceScratch()
    @ObservedObject private var gallery = MoodGalleryState.shared

    var body: some View {
        let p = mood.expression(intensity: intensity)
        let accent = FaceController.parse(SettingsStore.shared.face.accentHex)
        Button { gallery.select(mood) } label: {
            VStack(spacing: 3) {
                Canvas { ctx, size in
                    FaceShapes.draw(&ctx, size: size, p: p, accent: accent, now: 0, scratch: scratch)
                }
                .aspectRatio(0.62, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : Color.white.opacity(0.15), lineWidth: selected ? 2 : 1))
                Text(mood.rawValue).font(.system(size: 10)).foregroundStyle(.white.opacity(selected ? 1 : 0.65)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mood.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .harnessControl(id: "gallery.tile.\(mood.rawValue)") { gallery.select(mood) }
    }
}
