import SwiftUI

/// Whether the transcript/chat view is shown over the face (F06 replaces this with its drawer).
@MainActor
final class FaceHomeState: ObservableObject {
    static let shared = FaceHomeState()
    @Published var showChat = false
}

/// The app's main screen: the robot face, full screen on black. Tapping it opens the chat view (mic, personas,
/// transcript) until F06's drawer exists. Takes only the face holder: no pipeline text is observed here.
struct FaceHomeView: View {
    let holder: FaceHolder
    @ObservedObject private var home = FaceHomeState.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RobotFaceView(holder: holder)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { home.showChat = true }
                .harnessControl(id: "face.open") { home.showChat = true }
        }
        .statusBarHidden(true)
    }
}

/// Chat view over the face with a button back to it.
struct FaceChatOverlay: View {
    @ObservedObject private var home = FaceHomeState.shared

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            PipelineView()
            Button { home.showChat = false } label: {
                Image(systemName: "face.dashed").font(.title2).padding(14).background(.ultraThinMaterial, in: Circle())
            }
            .harnessControl(id: "face.close") { home.showChat = false }
            .padding(20)
            .padding(.bottom, 110)
        }
    }
}
