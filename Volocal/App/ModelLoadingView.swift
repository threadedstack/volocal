import SwiftUI

/// Model loading shows the face asleep (closed, drooping eyes) with the status underneath instead of a spinner;
/// `FaceHomeView` wakes it when the models are ready.
struct ModelLoadingView: View {
    @EnvironmentObject var pipeline: VoicePipeline
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        // F08: in landscape the status, error and Retry sit in a column beside the face (leading side).
        GeometryReader { geo in
            let sides = verticalSizeClass == .compact ? FaceSides(geo) : nil
            ZStack {
                Color.black.ignoresSafeArea()
                RobotFaceView(holder: FaceController.shared).ignoresSafeArea()
                status(landscape: sides != nil)
                    .frame(maxWidth: sides.map { min(240, $0.leading) } ?? .infinity, alignment: sides == nil ? .center : .leading)
                    .padding(.leading, sides == nil ? 0 : 8)
                    .padding(.bottom, sides == nil ? 48 : 16)
                    .frame(maxWidth: .infinity, alignment: sides == nil ? .center : .leading)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .statusBarHidden(true)
        .onAppear {
            FaceController.shared.apply(mood: .sleepy, intensity: 3)
            ThermalGovernor.shared.faceSleepy = true   // X04: the asleep (loading) face draws at the 15 fps ceiling; the sleepy MOOD in conversation does not
        }
    }

    private func status(landscape: Bool) -> some View {
        VStack(alignment: landscape ? .leading : .center, spacing: 6) {
            Spacer()
            Text(pipeline.loadingStatus ?? "Preparing...")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(landscape ? .leading : .center)
                .harnessFrame("loading.status")
            if let error = pipeline.currentError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, landscape ? 0 : 16)
                    .multilineTextAlignment(landscape ? .leading : .center)
                    .harnessFrame("loading.error")
                Button { Task { await pipeline.retryLLMLoad() } } label: {
                    Text(pipeline.isRetryingLLM ? "Retrying..." : "Retry")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 22).padding(.vertical, 8)
                        .background(.white.opacity(0.15), in: Capsule())
                        .foregroundStyle(.white)
                }
                .disabled(pipeline.isRetryingLLM)
                .harnessControl(id: "model.retry") { Task { await pipeline.retryLLMLoad() } }
                .harnessFrame("loading.retry")
            }
        }
    }
}
