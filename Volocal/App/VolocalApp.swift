import SwiftUI

@main
struct VolocalApp: App {
    @StateObject private var modelManager = UnifiedModelManager()
    @StateObject private var metrics = SystemMetrics()
    @StateObject private var pipeline = VoicePipeline()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if !modelManager.allModelsReady {
                    OnboardingView()
                        .environmentObject(modelManager)
                } else if !pipeline.isReady {
                    ModelLoadingView()
                        .environmentObject(pipeline)
                        .task {
                            pipeline.metrics = metrics
                            metrics.startMonitoring()
                            await pipeline.configure(
                                llmModelPath: modelManager.llmModelPath
                            )
                        }
                } else {
                    ContentView()
                        .environmentObject(modelManager)
                        .environmentObject(metrics)
                        .environmentObject(pipeline)
                        .overlay { MetricsOverlay().environmentObject(metrics) }
                }
            }
            #if DEBUG
            .task {
                HarnessCommands.install(modelManager: modelManager, pipeline: pipeline, metrics: metrics)
                Harness.shared.start()
            }
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                metrics.startMonitoring()
            case .inactive, .background:
                metrics.stopMonitoring()
            @unknown default:
                break
            }
        }
    }
}
