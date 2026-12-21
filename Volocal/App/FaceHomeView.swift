import SwiftUI

/// UI state of the face screen: whether the drawer is open, whether the face is the thing on screen (for the
/// harness `state.ui`), and the Settings sheet.
@MainActor
final class FaceHomeState: ObservableObject {
    static let shared = FaceHomeState()
    @Published var drawerVisible = false
    /// True while `FaceHomeView` is on screen (the root once the models are loaded).
    var faceOnScreen = false

    func toggleDrawer() {
        drawerVisible.toggle()
        VLog.logger("ui").info("[ui] drawer=\(drawerVisible ? "open" : "closed")")
    }
}

/// The app's main screen: the robot face, full screen on black, nothing else. Tapping anywhere toggles the
/// drawer; the transcript overlay (`face.transcript`) and the metrics bar are opt-in. The status dot is the only
/// always-on chrome and shows only when something is degraded. This view observes no pipeline text.
struct FaceHomeView: View {
    let holder: FaceController
    @EnvironmentObject var pipeline: VoicePipeline
    @ObservedObject private var home = FaceHomeState.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var settingsSheet = SettingsSheetState.shared
    @ObservedObject private var gallery = MoodGalleryState.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RobotFaceView(holder: holder)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { home.toggleDrawer() }
                .harnessControl(id: "face.toggleDrawer") { home.toggleDrawer() }
            if settings.face.transcript { TranscriptOverlay() }
            StatusDot()
            ThermalChip()   // X04: thermometer chip while the governor is throttling (serious/critical)
            if home.drawerVisible { DrawerOverlay() }
        }
        .statusBarHidden(true)
        .sheet(isPresented: $settingsSheet.isPresented) { SettingsRootView() }
        .fullScreenCover(isPresented: $gallery.isPresented) { MoodGalleryView() }
        .onAppear {
            home.faceOnScreen = true
            ThermalGovernor.shared.faceSleepy = false
            if holder.mood == .sleepy { holder.apply(mood: .neutral, intensity: 2) }   // wake from the loading face
            if scenePhase == .active { SceneTracker.shared.keepAwake(true) }
        }
        .onDisappear {
            home.faceOnScreen = false
            SceneTracker.shared.keepAwake(false)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { SceneTracker.shared.keepAwake(true) }
            if phase == .background { SceneTracker.shared.keepAwake(false) }
        }
    }
}

/// The small always-visible indicator on the face (spec 4A): hidden while all is well, amber on fallback, red
/// when the remote is unavailable, orange under serious/critical thermal state.
struct StatusDot: View {
    @ObservedObject private var route = RouteStatus.shared
    @EnvironmentObject var metrics: SystemMetrics

    private var color: Color? {
        if route.kind == .unavailable { return .red }
        if route.kind == .fallback { return .yellow }
        if route.kind == .thinking { return .cyan }
        if metrics.thermalState == .serious || metrics.thermalState == .critical { return .orange }
        return nil
    }

    var body: some View {
        if let color {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .allowsHitTesting(false)
                .accessibilityIdentifier("face.statusDot")
        }
    }
}
