import Combine
import Foundation

private let logger = VLog.logger("vision")

/// Wires the camera mode, the LLM mode and the active model's projector together (V04):
/// - the vision gate (`CameraService.visionBlocker` / `visionStatus` / `visionDownload`): the camera runs only when the active
///   LLM path can see, and the Camera settings say why it cannot;
/// - the projector lifecycle: loaded (`LocalLlamaProvider.loadVision`) while the camera mode is not `off` and the LLM mode needs
///   a local projector, freed otherwise. A model swap, a background park and a memory warning free it inside the provider;
///   this loads it again on demand.
///
/// Per LLM mode: `localOnly` and `remotePreferredWithLocalFallback` need the loaded local model's projector downloaded and loaded
/// (the fallback must see too); `remoteOnly` needs no local projector (the images go to the server).
@MainActor
final class VisionCoordinator {
    enum Need: Equatable {
        /// No local projector is wanted (camera off, or `remoteOnly`).
        case none
        case projector
    }

    /// The pure gate: what the LLM mode and the model's projector state say about vision.
    /// `blocker` is nil when vision is usable; `status` is the one-line state for Camera settings.
    struct Gate: Equatable {
        var blocker: String?
        var status: String?
        /// A projector download can fix the blocker (offers the Download action).
        var canDownload: Bool
    }

    static func gate(llmMode: LLMMode, record: ModelRecord?, projector: LocalModelStore.ProjectorStatus?, loadError: String? = nil) -> Gate {
        if llmMode == .remoteOnly {
            return Gate(blocker: nil, status: "The remote server sees the pictures", canDownload: false)
        }
        guard let record, let projector else {
            return Gate(blocker: "No model is loaded yet", status: "No model is loaded yet", canDownload: false)
        }
        switch projector {
        case .notNeeded:
            return Gate(blocker: "\(record.displayName) cannot see: it has no vision projector", status: "\(record.displayName) is text only", canDownload: false)
        case .downloaded:
            if let loadError { return Gate(blocker: nil, status: "\(record.displayName): projector failed to load (\(loadError))", canDownload: false) }
            return Gate(blocker: nil, status: "\(record.displayName): projector ready", canDownload: false)
        case .downloading:
            return Gate(blocker: "Downloading the vision projector", status: "\(record.displayName): downloading the vision projector", canDownload: false)
        case .missing:
            return Gate(blocker: "\(record.displayName) needs its vision projector (download it below)", status: "\(record.displayName): projector not downloaded", canDownload: true)
        case .failed:
            return Gate(blocker: "The vision projector download failed (download it again below)", status: "\(record.displayName): projector download failed", canDownload: true)
        }
    }

    private let llm: LLMManager
    private let camera: CameraService
    private let store: LocalModelStore
    private let settings: SettingsStore
    private var cancellables = Set<AnyCancellable>()
    private var running = false
    private var again = false
    private var loadError: String?
    private var failedPath: String?
    private(set) var lastReconcile = ""
    /// Called after every reconcile (the tool registry re-evaluates `look`'s `enabled`).
    var onChange: (() -> Void)?

    init(llm: LLMManager, camera: CameraService = .shared, store: LocalModelStore = .shared, settings: SettingsStore = .shared) {
        self.llm = llm; self.camera = camera; self.store = store; self.settings = settings
        install()
    }

    // MARK: State

    private var loadedRecord: ModelRecord? {
        guard let id = llm.loadedModelID ?? (settings.activeModelID.isEmpty ? nil : (settings.activeModelID as NSString).lastPathComponent) else { return nil }
        return store.record(fileName: id)
    }

    var currentGate: Gate {
        let r = loadedRecord
        return Self.gate(llmMode: settings.llm.mode, record: r, projector: r.map { store.projectorStatus(for: $0) }, loadError: loadError)
    }

    /// The camera is `onRequest` and the active path can see: the model may answer `[look]`.
    var isLookActive: Bool {
        guard settings.camera.mode == .onRequest, currentGate.blocker == nil else { return false }
        // A projector freed by a memory warning is reloaded by the next local turn (`ensureVision`): the path still sees.
        return settings.llm.mode == .remoteOnly || llm.local.isVisionLoaded || llm.local.visionPath != nil
    }

    // MARK: Wiring

    private func install() {
        camera.visionBlocker = { [weak self] in
            guard let self else { return "Vision is not available" }   // coordinator gone: blocked
            return self.currentGate.blocker                             // nil = usable
        }
        camera.visionStatus = { [weak self] in self?.currentGate.status }
        camera.visionDownload = { [weak self] in
            guard let self, self.currentGate.canDownload, let r = self.loadedRecord else { return nil }
            return { [weak self] in self?.downloadProjector(r) }
        }
        let trigger: () -> Void = { [weak self] in self?.reconcile() }
        settings.$camera.map(\.mode).removeDuplicates().sink { _ in trigger() }.store(in: &cancellables)
        settings.$llm.map(\.mode).removeDuplicates().sink { _ in trigger() }.store(in: &cancellables)
        llm.$loadState.sink { _ in trigger() }.store(in: &cancellables)
        store.$records.sink { _ in trigger() }.store(in: &cancellables)
        ModelDownloader.shared.$downloads.sink { _ in trigger() }.store(in: &cancellables)
        reconcile()
    }

    func downloadProjector(_ r: ModelRecord) {
        Task { @MainActor in
            do { _ = try await store.downloadProjector(for: r) } catch {
                logger.error("[vision] projector download failed to start: \(error.localizedDescription)")
                loadError = nil
            }
            camera.objectWillChange.send()
        }
    }

    /// Loads or frees the projector to match the camera mode, the LLM mode and the model; tells the camera to re-check its gate.
    /// Coalesces: calls made while one runs make it run once more.
    func reconcile() {
        again = true
        guard !running else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            while again {
                again = false
                await apply()
            }
        }
    }

    private func apply() async {
        defer { onChange?(); camera.reevaluate(); camera.objectWillChange.send() }
        let local = llm.local
        let wantProjector = settings.camera.mode != .off && settings.llm.mode != .remoteOnly
        guard local.isModelLoaded, !local.parkedForBackground else { return }
        let r = loadedRecord
        let url = r.flatMap { store.projectorURL(for: $0) }
        if wantProjector, let url {
            if local.isVisionLoaded, local.visionPath == url.path { return }
            if failedPath == url.path { return }
            while local.isGenerating { try? await Task.sleep(for: .milliseconds(200)) }
            do {
                try await local.loadVision(mmprojPath: url.path)
                loadError = nil; failedPath = nil
                lastReconcile = "loaded \(url.lastPathComponent)"
                logger.info("[vision] coordinator loaded projector=\(url.lastPathComponent) llm_mode=\(settings.llm.mode.rawValue) camera=\(settings.camera.mode.rawValue)")
            } catch is CancellationError {
                again = true   // the model was swapped meanwhile: look again
            } catch {
                loadError = error.localizedDescription; failedPath = url.path
                lastReconcile = "load failed"
                logger.error("[vision] coordinator load failed: \(error.localizedDescription)")
            }
        } else if !wantProjector, local.isVisionLoaded || local.visionPath != nil {
            while local.isGenerating { try? await Task.sleep(for: .milliseconds(200)) }
            await local.unloadVision()
            lastReconcile = "freed"
            logger.info("[vision] coordinator freed projector camera=\(settings.camera.mode.rawValue) llm_mode=\(settings.llm.mode.rawValue)")
        }
    }
}
