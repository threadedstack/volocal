import Foundation

private let logger = VLog.logger("llm")

/// Thin coordinator between the pipeline and the LLM backends (A07). It owns the on-device provider and exposes
/// the one `LLMBackend` the pipeline talks to; R02 turns it into the router that adds the remote backend with
/// local fallback. The pipeline never touches llama.cpp types: everything goes through `backend`.
@MainActor
final class LLMManager: ObservableObject {
    /// The on-device model (always present; model load/unload, sampling, template and prefix state live here).
    let local = LocalLlamaProvider()
    /// Replaces the backend the pipeline streams from (tests inject a mock; R02 installs the router).
    var backendOverride: LLMBackend?
    /// The backend that answers the next turn.
    var backend: LLMBackend { backendOverride ?? local }

    /// Called (on the MainActor) after the app resigned active and any in-flight decode was aborted.
    var onInterrupted: (() -> Void)? {
        get { local.onInterrupted }
        set { local.onInterrupted = newValue }
    }

    var isModelLoaded: Bool { local.isModelLoaded }
    var modelSizeBytes: UInt64 { local.modelSizeBytes }

    func loadModel(path: String) async throws {
        try await local.loadModel(path: path)
    }

    /// Hot swap (A07): unload the resident model, settle 100 ms, load `path`. Never two contexts resident;
    /// the newest request wins when several arrive back to back.
    func swapModel(path: String) async throws {
        logger.info("[llm.local] swap to=\((path as NSString).lastPathComponent) from=\(local.isModelLoaded ? "resident" : "none")")
        try await local.loadModel(path: path)
    }

    func unloadModel() { local.unloadModel() }

    /// Starts the next reply on the active backend.
    func streamResponse(messages: [ChatMessage]) -> AsyncThrowingStream<LLMEvent, Error> {
        backend.streamResponse(messages: messages, params: local.sampling)
    }

    func cancel() {
        backend.cancel()
        if backendOverride != nil { local.cancel() }
    }
}
