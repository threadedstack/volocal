#if DEBUG
import Foundation

/// V03 harness commands: `camera`, `camera_state`, `camera_frame`, `camera_source`, `camera_permission`, and the `camera` state section.
@MainActor
enum HarnessCommandsCamera {
    static func install() {
        let h = Harness.shared
        let cam = CameraService.shared
        let store = SettingsStore.shared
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
            guard let img = cam.newestFrame(maxSide: maxSide) else {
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

        // camera_source {files?: [name...], cycleMs?: 1000}: frames come from image files (Documents/harness/vision/<name>
        // or an absolute path) instead of the sensor; several files cycle every cycleMs. `{}` restores the sensor.
        h.register("camera_source") { args in
            let names = (args["files"] as? [String]) ?? []
            let urls = names.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : visionDir.appendingPathComponent($0) }
            try cam.useFixtureFrames(urls, cycleMs: (args["cycleMs"] as? Int) ?? 0)
            return state()
        }
    }
}
#endif
