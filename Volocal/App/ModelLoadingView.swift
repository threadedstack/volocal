import SwiftUI

/// Model loading shows the face asleep (closed, drooping eyes) with the status underneath instead of a spinner;
/// `FaceHomeView` wakes it when the models are ready.
struct ModelLoadingView: View {
    @EnvironmentObject var pipeline: VoicePipeline

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RobotFaceView(holder: FaceController.shared).ignoresSafeArea()
            VStack(spacing: 6) {
                Spacer()
                Text(pipeline.loadingStatus ?? "Preparing...")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.8))
                if let error = pipeline.currentError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.bottom, 48)
        }
        .statusBarHidden(true)
        .onAppear { FaceController.shared.apply(mood: .sleepy, intensity: 3) }
    }
}
