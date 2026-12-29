#if DEBUG
import Foundation

/// V03 harness commands: `camera`, `camera_state`, `camera_frame`, `camera_source`, `camera_permission`, and the `camera` state section.
@MainActor
enum HarnessCommandsCamera {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let cam = CameraService.shared
        let store = SettingsStore.shared
        pipeline.followCamera()
        let visionDir = h.root.appendingPathComponent("vision", isDirectory: true)

        func state() -> [String: Any] {
            var d: [String: Any] = [
                "permission": cam.permission.rawValue, "running": cam.isRunning, "shouldRun": cam.shouldRun,
                "mode": cam.mode.rawValue, "position": cam.position.rawValue, "intervalMs": store.camera.intervalMs,
                "framesPerSec": (cam.framesPerSec * 10).rounded() / 10, "framesProduced": cam.framesProduced,
                "deliveringFrames": cam.isDeliveringFrames, "forced": cam.forceRun, "blocker": cam.visionBlocker() ?? NSNull(),
                "source": cam.fixtureNames == nil ? "sensor" : "files",
            ]
            if let s = cam.sensorSize { d["sensorSize"] = [s.width, s.height] }
            if let s = cam.lastFrameSize { d["lastFrameSize"] = [s.width, s.height] }
            if let n = cam.fixtureNames { d["files"] = n }
            if let e = cam.lastError { d["error"] = e }
            return d
        }

        // camera {force?: Bool, mode?: off|onRequest|continuous, position?: front|back, intervalMs?: 50...5000}: sets Settings > Camera
        // and waits until the session matches. `force` runs the sensor although the vision gate blocks (until V04 installs it). It never asks for permission: use `camera_permission {request:true}`.
        h.register("camera") { args in
            if let f = args["force"] as? Bool { cam.forceRun = f }
            for (arg, key) in [("mode", "camera.mode"), ("position", "camera.position"), ("intervalMs", "camera.intervalMs")] {
                if let v = args[arg] { try store.set(key: key, value: v) }
            }
            let settled = await cam.waitUntilSettled(timeoutMs: (args["timeoutMs"] as? Int) ?? 6000)
            var d = state(); d["settled"] = settled
            return d
        }
        h.register("camera_state") { _ in state() }
        h.registerState("camera") { state() }

        // camera_permission {request?: Bool}: the permission state; `request` shows the iOS alert when not yet asked.
        h.register("camera_permission") { args in
            if (args["request"] as? Bool) == true { await cam.requestPermission() } else { cam.refreshPermission() }
            return state()
        }

        // camera_frame {save?: Bool, maxSide?: 512}: the newest frame (sensor or fixture) with pixel statistics; `save`
        // writes it to Documents/harness/vision/last.png.
        h.register("camera_frame") { args in
            let maxSide = (args["maxSide"] as? Int) ?? VisionImageSize.request
            guard let img = await cam.newestFrameOffMain(maxSide: maxSide) else {
                throw HarnessError("no camera frame (permission=\(cam.permission.rawValue) running=\(cam.isRunning) mode=\(cam.mode.rawValue))")
            }
            let st = ImageEncoding.stats(img)
            var d: [String: Any] = ["width": st.width, "height": st.height, "mean": (st.mean * 100).rounded() / 100,
                                    "stddev": (st.stddev * 100).rounded() / 100, "min": st.min, "max": st.max,
                                    "distinctRed": st.distinctRed, "id": img.id.uuidString, "source": cam.fixtureNames == nil ? "sensor" : "files"]
            if (args["save"] as? Bool) == true {
                try FileManager.default.createDirectory(at: visionDir, withIntermediateDirectories: true)
                let url = visionDir.appendingPathComponent("last.png")
                guard ImageEncoding.writePNG(img, to: url) else { throw HarnessError("could not write \(url.lastPathComponent)") }
                d["path"] = "Documents/harness/vision/last.png"
            }
            return d
        }

        // camera_source {files?: [name...], cycleMs?: 1000, perFrame?: false}: frames come from image files (Documents/harness/vision/<name>
        // or an absolute path) instead of the sensor; several files cycle every cycleMs, or with perFrame:true advance one per delivered frame. `{}` restores the sensor.
        h.register("camera_source") { args in
            let names = (args["files"] as? [String]) ?? []
            let urls = names.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : visionDir.appendingPathComponent($0) }
            try cam.useFixtureFrames(urls, cycleMs: (args["cycleMs"] as? Int) ?? 0, perFrame: (args["perFrame"] as? Bool) ?? false)
            pipeline.continuousFrames.clearWindow()   // another scene: the old source's frames are not part of it
            return state()
        }

        // wait_frames {count?: 1, timeout?: 60}: returns once `count` more frames were encoded (continuous mode), i.e. frames are flowing.
        h.register("wait_frames") { args in
            let cf = pipeline.continuousFrames
            let want = max(1, (args["count"] as? Int) ?? 1)
            let timeout = Double((args["timeout"] as? Int) ?? 60)
            let start = cf.stats.counters.encoded, t0 = Date()
            while cf.stats.counters.encoded - start < want {
                if Date().timeIntervalSince(t0) > timeout { throw HarnessError("wait_frames: \(cf.stats.counters.encoded - start)/\(want) frames encoded in \(Int(timeout)) s") }
                try await Task.sleep(for: .milliseconds(100))
            }
            return ["encoded": cf.stats.counters.encoded - start, "windowFrames": cf.window.count]
        }

        // frame_stats {seconds?: 10}: frames captured / encoded / dropped over the next `seconds` (per second and in total),
        // the encode time p50/p95, and what the last turn carried (frames, image tokens, ttft_ms).
        h.register("frame_stats") { args in
            let cf = pipeline.continuousFrames
            let seconds = max(1, min(120, (args["seconds"] as? Int) ?? 10))
            let start = cf.stats.counters
            var perSecond: [[String: Int]] = []
            var prev = start
            for _ in 0..<seconds {
                try await Task.sleep(for: .seconds(1))
                let c = cf.stats.counters
                perSecond.append(["captured": c.captured - prev.captured, "encoded": c.encoded - prev.encoded, "dropped": c.dropped - prev.dropped])
                prev = c
            }
            let end = cf.stats.counters
            let ms = Array(cf.stats.encodeMs.suffix(max(0, end.encoded - start.encoded)))
            let local = pipeline.llmManager.local
            var d: [String: Any] = [
                "seconds": seconds, "intervalMs": cf.intervalMs, "active": cf.active, "llmMode": store.llm.mode.rawValue,
                "captured": end.captured - start.captured, "encoded": end.encoded - start.encoded,
                "dropped": end.dropped - start.dropped, "failed": end.failed - start.failed,
                "capturedPerSec": Double(end.captured - start.captured) / Double(seconds),
                "encodedPerSec": Double(end.encoded - start.encoded) / Double(seconds),
                "droppedPerSec": Double(end.dropped - start.dropped) / Double(seconds),
                "perSecond": perSecond, "encodeMsMean": ms.isEmpty ? 0 : ms.reduce(0, +) / Double(ms.count), "encodeMsP50": FrameStats.percentile(ms, 0.5), "encodeMsP95": FrameStats.percentile(ms, 0.95),
                "tokensPerFrame": cf.tokensPerFrame, "contextTokens": local.contextTokens, "windowFrames": cf.window.count, "lastTurnTtftMs": local.lastTTFTms,
                "sensorFps": cam.framesPerSec, "source": cam.fixtureNames == nil ? "sensor" : "files",
            ]
            let lp = local.lastPrefix
            d["preDecodeCount"] = local.preDecodeCount
            d["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint())
            d["embedCache"] = local.visionCacheStats.map { ["count": $0.count, "mb": Double($0.bytes) / 1_048_576] } ?? NSNull()
            d["checkpointMB"] = MemoryBudget.mb(MemoryBudget.llmCheckpointBytes)
            d["lastTurnPinMode"] = cf.lastPinMode.rawValue
            d["lastTurnPrefixMode"] = lp?.mode.rawValue ?? "none"
            d["lastTurnReused"] = lp?.reused ?? 0
            d["lastTurnPrefillTokens"] = lp?.tokens ?? 0
            if let t = cf.lastTurn { d["lastTurnFrames"] = t.frames; d["lastTurnTokens"] = t.tokens }
            return d
        }

        // frame_turn {text, maxTokens?: 48}: one user turn through the local model at temperature 0, carrying the frames
        // the continuous window selects (the same `takeTurnFrames` the pipeline uses), without STT/TTS (Simulator).
        h.register("frame_turn") { args in
            guard let text = args["text"] as? String else { throw HarnessError("frame_turn needs text") }
            let llm = pipeline.llmManager.local
            guard await llm.ensureVision() else { throw HarnessError("vision is not loaded (vision_load first)") }
            let frames = pipeline.continuousFrames.takeTurnFrames()
            let turns = try await HarnessCommandsVision.play(llm, turns: [(text, frames)], reuse: true, maxTokens: (args["maxTokens"] as? Int) ?? 48)
            pipeline.continuousFrames.replyEnded()
            var d = turns[0]
            d["frames"] = frames.count; d["ttftMs"] = llm.lastTTFTms
            return d
        }
    }
}
#endif
