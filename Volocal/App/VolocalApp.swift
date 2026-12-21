import SwiftUI

@main
struct VolocalApp: App {
    @StateObject private var modelManager = UnifiedModelManager()
    @StateObject private var metrics = SystemMetrics()
    @StateObject private var pipeline = VoicePipeline()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        // `-VolocalOffline 1`: in-process network kill from process start (offline-first proof).
        OfflineGuard.shared.configureFromLaunchArguments()
        #endif
        // D03: a download that was running when the app was killed continues from its `.part`.
        if !Self.runningUnderTests { ModelDownloader.shared.resumeInterrupted() }
    }

    private static var runningUnderTests: Bool {
        #if DEBUG
        return Harness.isTestHost
        #else
        return false
        #endif
    }

    private var isTestHost: Bool {
        #if DEBUG
        return Harness.isTestHost
        #else
        return false
        #endif
    }

    /// `-VolocalUIFace` (UI tests, DEBUG only): the face screen with no models and no harness, so XCUITest can
    /// drive real touches through the drawer and settings without loading anything.
    private var isUIFaceHost: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-VolocalUIFace")
        #else
        return false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if isUIFaceHost {
                    ContentView()
                        .environmentObject(modelManager)
                        .environmentObject(metrics)
                        .environmentObject(pipeline)
                } else if isTestHost {
                    // Hosted unit tests: never load STT/TTS/LLM or start the harness.
                    Color.clear
                } else if !modelManager.allModelsReady {
                    OnboardingView()
                        .environmentObject(modelManager)
                } else if !pipeline.isReady {
                    ModelLoadingView()
                        .environmentObject(pipeline)
                        .task {
                            pipeline.metrics = metrics
                            metrics.startMonitoring()
                            let settings = SettingsStore.shared
                            // One id for apply, the sentinel and the harness persistence.
                            let modelID = settings.activeModelID.isEmpty ? ModelRegistry.llmFilename : settings.activeModelID
                            settings.apply(to: pipeline, modelID: modelID)
                            // P01: the active persona's prompt + sampling go in before the model loads (no model switch yet).
                            let personas = PersonaStore.shared
                            personas.llm = pipeline.llmManager
                            LocalModelStore.shared.host = pipeline.llmManager
                            await personas.applyActive(switchModel: false)
                            settings.beginLoading(modelID: modelID)
                            await pipeline.configure(
                                llmModelPath: modelManager.llmModelPath
                            )
                            settings.endLoading()
                            // Re-apply with the model resident: fitted to its n_ctx, GGUF sampling base, persona default model.
                            await personas.applyActive()
                        }
                } else {
                    ContentView()
                        .environmentObject(modelManager)
                        .environmentObject(metrics)
                        .environmentObject(pipeline)
                        .onAppear { FaceController.shared.bind(pipeline: pipeline) }
                        .overlay { MetricsOverlay().environmentObject(metrics) }
                }
            }
            #if DEBUG
            .task {
                guard !Harness.isTestHost, !isUIFaceHost else { return }
                HarnessCommands.install(modelManager: modelManager, pipeline: pipeline, metrics: metrics)
                Harness.shared.start()
            }
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            SceneTracker.shared.handle(newPhase)
            ModelDownloader.shared.setAppActive(newPhase == .active)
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
