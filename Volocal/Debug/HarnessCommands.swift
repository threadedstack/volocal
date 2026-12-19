#if DEBUG
import AVFoundation
import Foundation

/// App-level harness commands. Feature modules add their own via `Harness.shared.register`.
@MainActor
enum HarnessCommands {
    private static var installed = false

    static func install(modelManager: UnifiedModelManager, pipeline: VoicePipeline, metrics: SystemMetrics) {
        guard !installed else { return }
        installed = true
        let h = Harness.shared
        HarnessCommandsCore.install(pipeline: pipeline)

        h.registerState("models") {
            var out: [String: Any] = ["allReady": modelManager.allModelsReady]
            for (type, state) in modelManager.modelStates {
                out[type.rawValue] = String(describing: state)
            }
            return out
        }
        h.registerState("pipeline") {
            [
                "isReady": pipeline.isReady,
                "state": String(describing: pipeline.state),
                "loadingStatus": pipeline.loadingStatus ?? "",
                "error": pipeline.currentError ?? "",
                "currentTranscript": pipeline.currentTranscript,
                "partialTranscript": pipeline.partialTranscript,
                "currentResponse": pipeline.currentResponse,
                "history": pipeline.conversationHistory.map { ["role": "\($0.role)", "text": $0.text] },
            ] as [String: Any]
        }
        h.registerState("metrics") {
            [
                "memoryMB": SystemMetrics.appMemoryMB(),
                "gpuMemoryMB": metrics.gpuMemoryMB,
                "cpuPercent": metrics.cpuPercent,
                "thermal": metrics.thermalStateLabel,
                "components": metrics.componentMemory,
            ] as [String: Any]
        }

        h.registerState("memory") { MemoryBudget.snapshot() }
        // A00: footprint/available/ceiling/per-component deltas/boot peak. `peak:true` also samples
        // phys_footprint every 100 ms for `seconds` (default 0) and reports the high-water mark.
        h.register("memory") { args in
            var out = MemoryBudget.snapshot()
            if args["peak"] as? Bool == true {
                let seconds = min(max((args["seconds"] as? Double) ?? 0, 0), 120)
                let sampler = MemoryBudget.PeakSampler()
                sampler.start()
                defer { sampler.stop() }
                if seconds > 0 { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
                let p = sampler.stop()
                out["windowPeakMB"] = MemoryBudget.mb(p)
                out["windowSamples"] = sampler.sampleCount
            }
            return out
        }
        h.register("download_models") { _ in
            Task { await modelManager.downloadAllModels() }
            return "started"
        }
        h.register("inject_transcript") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            pipeline.debugInjectUtterance(text)
            return "injected"
        }
        // Feeds a WAV/AIFF from the app container (path relative to Documents) into the live
        // STT input stream at real-time pace, as if spoken into the mic. Starts listening if idle.
        h.register("inject_audio") { args in
            guard let rel = args["path"] as? String else { throw HarnessError("missing path") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let file = try AVAudioFile(forReading: docs.appendingPathComponent(rel))
            if pipeline.state == .idle { pipeline.toggleListening() }
            try await Task.sleep(for: .milliseconds(300))
            guard let continuation = pipeline.sharedAudio.bridge.inputContinuation else {
                throw HarnessError("STT input stream not active")
            }
            let bridge = pipeline.sharedAudio.bridge
            bridge.micMuted = true
            defer { bridge.micMuted = false }
            let format = file.processingFormat
            let chunk: AVAudioFrameCount = 4096
            var frames = 0
            while file.framePosition < file.length {
                guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
                try file.read(into: buf, frameCount: chunk)
                if buf.frameLength == 0 { break }
                frames += Int(buf.frameLength)
                continuation.yield(buf)
                try await Task.sleep(for: .seconds(Double(buf.frameLength) / format.sampleRate))
            }
            // Trailing silence so end-of-utterance fires.
            if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) {
                silence.frameLength = chunk
                for ch in 0..<Int(format.channelCount) {
                    silence.floatChannelData?[ch].update(repeating: 0, count: Int(chunk))
                }
                for _ in 0..<Int(1.5 * format.sampleRate / Double(chunk)) {
                    continuation.yield(silence)
                    try await Task.sleep(for: .seconds(Double(chunk) / format.sampleRate))
                }
            }
            return ["frames": frames, "sampleRate": format.sampleRate]
        }
        h.register("wait_history") { args in
            let count = (args["count"] as? Int) ?? 2
            let timeout = (args["timeout"] as? Double) ?? 60
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                if pipeline.conversationHistory.count >= count,
                   pipeline.state == .listening || pipeline.state == .idle {
                    return pipeline.conversationHistory.map { ["role": "\($0.role)", "text": $0.text] }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw HarnessError("timeout: history=\(pipeline.conversationHistory.count) state=\(pipeline.state)")
        }
        h.register("toggle_listening") { _ in
            pipeline.toggleListening()
            return String(describing: pipeline.state)
        }
        h.register("reset_chat") { _ in
            pipeline.resetChat()
            return "reset"
        }
        // Waits until the pipeline returns to listening/idle after a turn (or timeout).
        h.register("wait_turn") { args in
            let timeout = (args["timeout"] as? Double) ?? 60
            let start = Date()
            try await Task.sleep(for: .milliseconds(300))
            while Date().timeIntervalSince(start) < timeout {
                if pipeline.state == .listening || pipeline.state == .idle { return pipeline.conversationHistory.last?.text ?? "" }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw HarnessError("timeout waiting for turn; state=\(pipeline.state)")
        }
    }
}
#endif
