import SwiftUI

private let logger = VLog.logger("model")

@main
struct VolocalApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var modelManager = UnifiedModelManager()
    @StateObject private var metrics = SystemMetrics()
    @StateObject private var pipeline = VoicePipeline()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        _ = MemoryBudget.launchLimit   // the limit is read before any model loads
        #if DEBUG
        // `-VolocalOffline 1`: in-process network kill from process start (offline-first proof).
        OfflineGuard.shared.configureFromLaunchArguments()
        #endif
        // D03: a download that was running when the app was killed continues from its `.part`.
        if !Self.runningUnderTests {
            Self.bootStart = DispatchTime.now().uptimeNanoseconds
            NetworkGate.shared.start()
            _ = CameraService.shared   // follows Settings > Camera and the scene from launch
            PerceptionSenses.watchMode()   // the senses of perception mode run while the LLM mode is perception
            ModelDownloader.shared.resumeInterrupted()
        }
    }

    /// Monotonic ns at `init` (X01 boot timing).
    private static var bootStart: UInt64 = 0

    /// `[boot] offline|online ready_ms=<n>`: cold-boot time from app init to a ready pipeline. "offline" means the
    /// DEBUG network kill is on or the device has no network path; the boot used no network either way.
    @MainActor private static func logBootReady() {
        guard bootStart > 0 else { return }
        let ms = Int((DispatchTime.now().uptimeNanoseconds - bootStart) / 1_000_000)
        let offline = NetworkGate.shared.isOffline
        VLog.logger("boot").info("[boot] \(offline ? "offline" : "online") ready_ms=\(ms)")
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

    /// `-VolocalScreen face|onboarding|loading` (DEBUG only): that screen with the harness running and no model
    /// load, so its layout can be checked on any target. `-VolocalScreenError <text>` gives the loading screen
    /// an error to show.
    private var debugScreen: String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: "VolocalScreen")
        #else
        return nil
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
                } else if debugScreen == "face" {
                    ContentView()
                        .environmentObject(modelManager)
                        .environmentObject(metrics)
                        .environmentObject(pipeline)
                        .overlay { MetricsOverlay().environmentObject(metrics) }
                } else if debugScreen == "onboarding" {
                    OnboardingView()
                        .environmentObject(modelManager)
                } else if debugScreen == "loading" {
                    ModelLoadingView()
                        .environmentObject(pipeline)
                        .onAppear { pipeline.currentError = UserDefaults.standard.string(forKey: "VolocalScreenError") }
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
                            // D06: which model boots. The persisted selection if it is downloaded and fits; the default
                            // otherwise; a leftover loading sentinel (died mid-load) retries trusted models with a smaller
                            // context and falls back from an untrusted one that died twice.
                            let selector = ModelSelector.shared
                            selector.follow(pipeline.llmManager)
                            selector.onSwapped = { await PersonaStore.shared.applyActive(switchModel: false) }
                            let boot = ModelBoot.decide(
                                active: settings.activeModelID, lastGood: settings.lastGoodModelID,
                                stale: settings.staleSentinelAtLaunch, crashed: ModelSentinel.shared.crashAtLaunch,
                                defaultFile: ModelRegistry.llmFilename,
                                resolve: { ModelResolver.resolve($0) },
                                isBad: { ModelSentinel.shared.isBad($0) },
                                markBad: { ModelSentinel.shared.markBad(path: $0) },
                                fit: { ModelFit.classify($0, residentLLMBytes: 0).fit })
                            logger.info("[model] boot file=\(boot.file) persisted=\(settings.activeModelID.isEmpty ? "-" : settings.activeModelID) trusted=\(boot.trusted) badMarked=\(boot.markedBad ?? "-") notice=\(boot.notice ?? "-")")
                            selector.noteBoot(boot)
                            if let r = settings.recoveredOverride {
                                selector.noteContextRecovery(size: r.value, automatic: ModelFit.plannedContext(forModelID: r.modelID))
                            }
                            let modelID = boot.file
                            if settings.activeModelID != modelID { settings.activeModelID = modelID }
                            settings.apply(to: pipeline, modelID: modelID)
                            // P01: the active persona's prompt + sampling go in before the model loads (no model switch yet).
                            let personas = PersonaStore.shared
                            personas.llm = pipeline.llmManager
                            RuleStore.shared.llm = pipeline.llmManager
                            LocalModelStore.shared.host = pipeline.llmManager
                            await personas.applyActive(switchModel: false)
                            // `LLMManager` writes and clears the `loading <id>` sentinel around the load itself.
                            await pipeline.attachTimeline(.shared)
                            // The search model is required (context plan 4.9): loaded before the chat model, and never freed.
                            pipeline.loadingStatus = "Loading search model..."
                            do { try await EmbedderModel.shared.load() } catch {
                                logger.error("[embed] boot load failed: \(error.localizedDescription)")
                                pipeline.loadingStatus = "The search model could not be loaded."
                                return
                            }
                            await pipeline.configure(llmModelPath: boot.path ?? modelManager.llmModelPath, trusted: boot.trusted)
                            if let err = pipeline.currentError, !pipeline.isReady { selector.recordBootFailure(id: modelID, reason: err) }
                            else if pipeline.isReady, boot.path != nil, pipeline.llmManager.isModelLoaded { settings.lastGoodModelID = modelID }
                            if pipeline.isReady { Self.logBootReady() }
                            // Re-apply with the model resident: fitted to its n_ctx, GGUF sampling base, persona default model.
                            await personas.applyActive()
                            // Search (context plan 4.9): vectors are written in the breaks of the conversation.
                            pipeline.startMemorySearch()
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
            .task {
                // The saved conversation is put back as soon as the app is up, before any model has loaded.
                if !isTestHost { await pipeline.attachTimeline(.shared) }
            }
            #if DEBUG
            .overlay(alignment: .topLeading) { SenseAccessProbe() }
            .task {
                // `-VolocalGrantSenses` (UI test): ask for every permission of perception mode now so the system alerts can be tapped.
                if !Harness.isTestHost, ProcessInfo.processInfo.arguments.contains("-VolocalGrantSenses") { PerceptionSenses.shared.enter() }
                // `-VolocalRequestCamera` (UI test): ask for camera access now so the system alert can be tapped.
                if !Harness.isTestHost, ProcessInfo.processInfo.arguments.contains("-VolocalRequestCamera") {
                    await CameraService.shared.requestPermission()
                }
                guard !Harness.isTestHost, !isUIFaceHost else { return }
                HarnessCommands.install(modelManager: modelManager, pipeline: pipeline, metrics: metrics)
                HarnessCommandsPerf.install(pipeline: pipeline)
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
