#if DEBUG
import Darwin
import SwiftUI
import UIKit

/// F04/F06 harness: `set_mood`, `set_route_status`, `face_snapshot`, `fps`, and the `face` state section.
@MainActor
enum HarnessCommandsFace {
    /// F08: orientation fields of `state.ui`, read from the window scene (not `UIDevice`).
    @MainActor static func orientationState() -> [String: Any] {
        let window = Harness.keyWindow()
        let size = window?.bounds.size ?? .zero
        let insets = window?.safeAreaInsets ?? .zero
        let landscape = window?.windowScene?.interfaceOrientation.isLandscape ?? false
        let mask = OrientationController.mask
        var supported: [String] = []
        if mask.contains(.portrait) { supported.append("portrait") }
        if mask.contains(.landscapeLeft) { supported.append("landscapeLeft") }
        if mask.contains(.landscapeRight) { supported.append("landscapeRight") }
        let half = FaceLayout.eyeHalfSpan * FaceLayout(size).W
        return ["orientation": landscape ? "landscape" : "portrait",
                "orientationLock": OrientationController.lock.rawValue,
                "supportedOrientations": supported,
                "size": [size.width, size.height],
                "safeArea": [insets.top, insets.left, insets.bottom, insets.right],
                "eyeSpan": [size.width / 2 - half, size.width / 2 + half]]
    }

    @MainActor static func awaitOrientation(_ to: String, timeoutMs: Double) async throws -> [String: Any] {
        let deadline = CACurrentMediaTime() + timeoutMs / 1000
        var last = CGSize.zero
        while CACurrentMediaTime() < deadline {
            if let window = Harness.keyWindow(), let scene = window.windowScene {
                let size = window.bounds.size
                let landscape = to == "landscape"
                if scene.interfaceOrientation.isLandscape == landscape, (size.width > size.height) == landscape, size == last {
                    return ["ok": true, "orientation": to, "size": [size.width, size.height]]
                }
                last = size
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw HarnessError("timeout waiting for \(to)")
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let holder = FaceController.shared

        // No canvas draws the face while it is off screen (the model-download screen, a Simulator without models), and
        // then nothing would advance it. The harness ticks it at 60 Hz in that case so face_state / record_state read a
        // living face; whenever a real canvas is drawing, this does nothing.
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .milliseconds(16))
                if CACurrentMediaTime() - holder.lastTickMedia > 0.1 { _ = holder.tick(now: FaceClock.systemNow()) }
            }
        }

        /// `afterMs` (a command argument): waits that long on the app side and adds a `face_state` dump as `after`, so
        /// short envelopes (a 180 ms blink) are sampled inside the app, not after the harness round trip.
        func withAfter(_ args: [String: Any], _ out: [String: Any], defaultMs: Double = 0) async -> [String: Any] {
            let ms = (args["afterMs"] as? Double) ?? defaultMs
            guard ms > 0 else { return out }
            try? await Task.sleep(for: .milliseconds(ms))
            var o = out; o["after"] = faceDump(); return o
        }

        func faceDump() -> [String: Any] {
            func dump(_ p: ExpressionParams) -> [String: Any] {
                Dictionary(uniqueKeysWithValues: ExpressionParams.Field.allCases.map { ("\($0)", p[$0]) })
            }
            return ["mood": holder.mood.rawValue, "intensity": holder.intensity, "settleMs": holder.mood.meta.settleMs, "phase": holder.phase.rawValue,
                    "target": dump(holder.target), "layeredTarget": dump(holder.layeredTarget), "current": dump(holder.current),
                    "output": dump(holder.output),
                    "levels": ["input": holder.inLevel, "output": holder.outLevel],
                    "reactions": holder.reactionStates(),
                    "thinking": ["expression": holder.thinking?.rawValue ?? NSNull(), "last": holder.lastThinking?.rawValue ?? NSNull(),
                                 "form": holder.thinkingForm.rawValue, "turns": holder.thinkingTurns, "ackCount": holder.ackCount,
                                 "ack": holder.lastAck?.kind.rawValue ?? NSNull(), "ackPhase": holder.lastAck?.phase.rawValue ?? NSNull(),
                                 "weight": holder.thinking == nil ? 0 : Double(holder.thinkingWeight(holder.thinkingWait))] as [String: Any],
                    "secondsToSleep": holder.secondsToSleep() ?? NSNull(),
                    "idleMotion": holder.idleMotion, "sleepAfter": holder.sleepAfter,
                    "saccade": ["x": holder.saccade.x, "y": holder.saccade.y], "drift": ["x": holder.drift.x, "y": holder.drift.y],
                    "extras": Dictionary(uniqueKeysWithValues: ExpressionParams.Field.allCases.filter { $0.isExtra }.map { ("\($0)", holder.output[$0]) }),
                    "frozen": holder.frozenNow != nil, "extrasOff": holder.extrasOff,
                    "accent": SettingsStore.shared.face.accentHex] as [String: Any]
        }

        h.registerState("face") { faceDump() }
        // `face_state`: the same dump as a command (mood, phase, target/layeredTarget/current/output params, levels, reactions).
        h.register("face_state") { _ in faceDump() }

        // `face_pause{on}`: stops (true) or restarts (false) the face's frame schedule. Measurement switch for GPU contention, not a setting.
        h.register("face_pause") { args in
            FaceDebugPause.shared.paused = (args["on"] as? Bool) ?? true
            return ["paused": FaceDebugPause.shared.paused]
        }

        // `set_phase{phase,hold}`: shows the phase for `hold` seconds (default 5), then the face follows the pipeline again.
        h.register("set_phase") { args in
            guard let word = args["phase"] as? String, let p = PipelinePhase(word: word) else {
                throw HarnessError("unknown phase: \((args["phase"] as? String) ?? "<missing>") (\(PipelinePhase.allCases.map(\.rawValue).joined(separator: "|")))")
            }
            let hold = (args["hold"] as? Double) ?? 5
            holder.force(phase: p, hold: hold)
            return await withAfter(args, ["phase": holder.phase.rawValue, "hold": hold])
        }

        // `trigger_reaction{name}`: fires one reaction envelope (blink|doubleTake|wince|nod); `face_state.reactions` lists it while active.
        h.register("trigger_reaction") { args in
            guard let word = args["name"] as? String, let r = FaceReaction(rawValue: word) else {
                throw HarnessError("unknown reaction: \((args["name"] as? String) ?? "<missing>") (\(FaceReaction.allCases.map(\.rawValue).joined(separator: "|")))")
            }
            let before = faceDump()
            holder.trigger(r)
            var out: [String: Any] = ["name": r.rawValue, "atMs": FileLogSink.monotonicMs(), "before": before]
            out = await withAfter(args, out, defaultMs: 100)
            return out
        }

        // `set_mood{mood,intensity?,hold?}`: the face springs to the mood's expression (same path as a pipeline mood event).
        h.register("set_mood") { args in
            guard let word = args["mood"] as? String, let mood = Mood.resolveExact(word) else {
                throw HarnessError("unknown mood: \((args["mood"] as? String) ?? "<missing>")")
            }
            let n = (args["intensity"] as? Int) ?? Int((args["intensity"] as? Double) ?? 2)
            holder.apply(mood: mood, intensity: n, hold: (args["hold"] as? Double) ?? 0)
            return await withAfter(args, ["mood": mood.rawValue, "intensity": holder.intensity, "atMs": FileLogSink.monotonicMs()])
        }

        h.registerState("ui") {
            let home = FaceHomeState.shared
            let app = UIApplication.shared
            let ui: [String: Any] = ["screen": home.faceOnScreen ? "face" : "loading",
                    "idleTimerDisabled": app.isIdleTimerDisabled,
                    "drawerVisible": home.drawerVisible,
                    "settingsPresented": SettingsSheetState.shared.isPresented,
                    "settingsTab": SettingsSheetState.shared.isPresented ? SettingsSheetState.shared.tab.rawValue : NSNull(),
                    "transcriptVisible": SettingsStore.shared.face.transcript,
                    "metricsVisible": SettingsStore.shared.face.metricsOverlay,
                    "chip": RouteStatus.shared.chipLabel(mode: SettingsStore.shared.llm.mode),
                    "route": RouteStatus.shared.kind.rawValue,
                    "remote": RemoteSettingsModel.shared.json,
                    "brain": BrainSettingsModel.shared.json,
                    "statusDot": RouteStatus.shared.kind != .ok || pipeline.metrics?.thermalState == .serious
                        || pipeline.metrics?.thermalState == .critical,
                    "backgroundCount": SceneTracker.shared.backgroundCount,
                    "foregroundCount": SceneTracker.shared.foregroundCount]
            return ui.merging(orientationState()) { a, _ in a }
        }

        // `rotate{to: portrait|landscape}`: turns the interface the way a turn of the phone does; refused when the
        // orientation lock excludes it. `await_orientation{to, timeoutMs?}`: returns once the interface is there and
        // the window has stopped resizing.
        h.register("rotate") { args in
            guard let to = args["to"] as? String, to == "portrait" || to == "landscape" else { throw HarnessError("rotate needs to: portrait|landscape") }
            guard OrientationController.request(landscape: to == "landscape") else {
                throw HarnessError("the orientation lock (\(OrientationController.lock.rawValue)) excludes \(to)")
            }
            return try await awaitOrientation(to, timeoutMs: (args["timeoutMs"] as? Double) ?? 5000)
        }
        // `ui_frames`: where the views tagged `.harnessFrame(id)` are now, `[x, y, w, h]` in window coordinates. It
        // answers once the layout has settled (two equal reads 100 ms apart, at most 3 s).
        h.register("ui_frames") { _ in
            var last = HarnessFrames.shared.frames
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let now = HarnessFrames.shared.frames
                if now == last { break }
                last = now
            }
            return HarnessFrames.shared.json
        }
        // `seed_history{messages: [{role: user|assistant, text}]}`: sets the conversation shown (no LLM, no speech).
        // The messages are saved like live turns (after a reset marker), so each has its row and `seq`.
        h.register("seed_history") { args in
            HarnessCommands.harnessTurnMark = nil
            guard let list = args["messages"] as? [[String: Any]] else { throw HarnessError("seed_history needs messages: [{role, text}]") }
            let messages: [(ConversationMessage.Role, String)] = try list.map { m in
                guard let text = m["text"] as? String, let role = m["role"] as? String, role == "user" || role == "assistant" else {
                    throw HarnessError("each message needs role: user|assistant and text")
                }
                return (role == "user" ? .user : .assistant, text)
            }
            pipeline.debugSeedHistory(messages)
            return ["ok": true, "count": pipeline.conversationHistory.count] as [String: Any]
        }
        // `onboarding_scroll{to: download}`: scrolls the onboarding content to the download button (not pressed).
        h.register("onboarding_scroll") { args in
            guard let to = args["to"] as? String, to == "download" else { throw HarnessError("onboarding_scroll needs to: download") }
            OnboardingScroll.shared.target = to
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ["ok": true, "to": to] as [String: Any]
        }
        h.register("await_orientation") { args in
            guard let to = args["to"] as? String, to == "portrait" || to == "landscape" else { throw HarnessError("await_orientation needs to: portrait|landscape") }
            return try await awaitOrientation(to, timeoutMs: (args["timeoutMs"] as? Double) ?? 5000)
        }

        // `open_settings{tab?}` / `close_settings`: the settings drawer (same state the drawer's Settings button and Done use).
        h.register("open_settings") { args in
            var tab: SettingsTab?
            if let word = args["tab"] as? String {
                guard let t = SettingsTab(word: word) else {
                    throw HarnessError("unknown tab: \(word) (\(SettingsTab.allCases.map(\.rawValue).joined(separator: "|")))")
                }
                tab = t
            }
            let s = SettingsSheetState.shared
            s.open(tab)
            try? await Task.sleep(nanoseconds: 800_000_000)
            return ["ok": true, "presented": s.isPresented, "tab": s.tab.rawValue] as [String: Any]
        }
        // `brain_scroll{to}`: scrolls the Brain tab to a section (mode|model|context|sampling|template) for screenshots.
        h.register("brain_scroll") { args in
            guard let to = args["to"] as? String, BrainSettingsModel.sectionIDs.contains(to) else {
                throw HarnessError("brain_scroll needs to: \(BrainSettingsModel.sectionIDs.joined(separator: "|"))")
            }
            BrainSettingsModel.shared.scrollTarget = to
            try? await Task.sleep(nanoseconds: 600_000_000)
            return ["ok": true, "to": to] as [String: Any]
        }
        h.register("close_settings") { _ in
            SettingsSheetState.shared.close()
            try? await Task.sleep(nanoseconds: 500_000_000)
            return ["ok": true, "presented": SettingsSheetState.shared.isPresented] as [String: Any]
        }

        // `set_route_status{kind: ok|fallback|unavailable, detail?}`: drives the status dot and chip the same way the
        // router (R02) does, so the indicator is provable before a real fallback can be provoked.
        h.register("set_route_status") { args in
            guard let word = args["kind"] as? String, let kind = RouteStatus.Kind(rawValue: word) else {
                throw HarnessError("kind must be ok|fallback|unavailable")
            }
            RouteStatus.shared.set(kind, detail: (args["detail"] as? String) ?? "")
            return ["route": kind.rawValue]
        }

        // `freeze_face{on}`: stop the face clock (particles, drift, blinks hold still) so renders are repeatable.
        h.register("freeze_face") { args in
            let on = (args["on"] as? Bool) ?? true
            holder.frozenNow = on ? Date().timeIntervalSinceReferenceDate : nil
            if !on { holder.extrasOff = false }
            return ["frozen": on]
        }

        // `extras_diff{extra,name}`: freezes the face, captures it with the extra drawn and again with every extra
        // forced to 0, and reports the pixel difference inside the extra's region (and outside it, for reference).
        h.register("extras_diff") { args in
            guard FaceHomeState.shared.faceOnScreen else { throw HarnessError("extras_diff needs the face showing") }
            guard let word = args["extra"] as? String, let f = ExpressionParams.Field.allCases.first(where: { $0.isExtra && "\($0)" == word })
            else { throw HarnessError("unknown extra: \((args["extra"] as? String) ?? "<missing>")") }
            guard let window = Harness.keyWindow() else { throw HarnessError("no key window") }
            let name = (args["name"] as? String) ?? "extras"
            // @MainActor is explicit: a local async func is nonisolated, so after the sleep it resumed on a cooperative-pool
            // thread and UIKit's drawHierarchy(afterScreenUpdates:) aborted (NSAssertionHandler in UIWindow.setRootViewController).
            @MainActor func grab(_ file: String) async throws -> HarnessCommandsFace.Pixels {
                try await Task.sleep(for: .milliseconds(250))
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                guard let png = image.pngData(), let cg = image.cgImage else { throw HarnessError("capture failed") }
                try png.write(to: h.outbox.appendingPathComponent(file), options: .atomic)
                return Pixels(cg)
            }
            let strength = holder.current[f]
            holder.frozenNow = Date().timeIntervalSinceReferenceDate
            defer { holder.frozenNow = nil; holder.extrasOff = false }
            holder.extrasOff = false
            let on = try await grab("\(name).png")
            holder.extrasOff = true
            let off = try await grab("\(name)-off.png")
            let scale = CGFloat(on.width) / window.bounds.width
            let r = FaceExtras.region(f, in: window.bounds.size)
            let rect = CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale)
            let full = CGRect(x: 0, y: 0, width: on.width, height: on.height)
            let mood = holder.mood.rawValue
            // The pixel loops (up to ~10M samples at 3x) run off the main thread so the UI never stalls for them.
            let (regionRMSE, frameRMSE) = await Task.detached(priority: .userInitiated) { (on.rmse(off, rect), on.rmse(off, full)) }.value
            return ["extra": word, "strength": strength, "mood": mood, "regionRMSE": regionRMSE,
                    "frameRMSE": frameRMSE, "path": "harness/outbox/\(name).png"] as [String: Any]
        }

        // `face_snapshot{name}`: screenshot of the screen while the face is showing, plus pixel facts about it:
        // the four corner pixels and the mean luminance of the eye region.
        h.register("face_snapshot") { args in
            guard !FaceHomeState.shared.drawerVisible else { throw HarnessError("face_snapshot needs the drawer closed") }
            let name = (args["name"] as? String) ?? "face"
            guard let window = Harness.keyWindow() else { throw HarnessError("no key window") }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            guard let png = image.pngData() else { throw HarnessError("png encode failed") }
            try png.write(to: h.outbox.appendingPathComponent("\(name).png"), options: .atomic)
            guard let cg = image.cgImage else { throw HarnessError("no cgImage") }
            let px = Pixels(cg)
            let w = px.width, hh = px.height
            let corners = [(0, 0), (w - 1, 0), (0, hh - 1), (w - 1, hh - 1)].map { px.hex($0.0, $0.1) }
            let scale = CGFloat(w) / window.bounds.width
            let r = FaceShapes.eyeRegion(in: window.bounds.size)
            let lum = px.meanLuminance(CGRect(x: r.minX * scale, y: r.minY * scale, width: r.width * scale, height: r.height * scale))
            return ["path": "harness/outbox/\(name).png", "width": w, "height": hh, "corners": corners, "eyeRegionLuminance": lum,
                    "mood": holder.mood.rawValue] as [String: Any]
        }

        // `fps{seconds,withLLM}`: render rate of the Canvas closure (invocations, not display-link ticks), frame-time
        // p95, dropped %, heap allocations per frame inside the closure against an empty-Canvas baseline, heap growth.
        // withLLM injects a ~600-token user turn at t0 and reports the prefill (t0 -> first reply token) and decode
        // (first token -> end of the turn) windows separately; `seconds` is the window of the runs without the model.
        h.register("fps") { args in
            guard !FaceHomeState.shared.drawerVisible else { throw HarnessError("fps needs the drawer closed") }
            let seconds = min(max((args["seconds"] as? Double) ?? 10, 2), 60)
            let withLLM = (args["withLLM"] as? Bool) ?? false
            let stats = FaceFrameStats.shared

            VLAllocCountStart()
            defer { VLAllocCountStop(); stats.emptyCanvas = false }

            // Baseline: an empty Canvas closure (the scope itself and SwiftUI's own closure cost).
            stats.emptyCanvas = true
            try await Task.sleep(for: .milliseconds(500))
            stats.reset()
            try await Task.sleep(for: .seconds(2))
            let baseFrames = stats.count
            var ba: Int64 = 0, bb: Int64 = 0
            VLAllocCountRead(&ba, &bb)
            stats.emptyCanvas = false
            try await Task.sleep(for: .milliseconds(500))

            if withLLM, !pipeline.isReady { throw HarnessError("pipeline not ready") }
            stats.reset()
            var a0: Int64 = 0, b0: Int64 = 0
            VLAllocCountRead(&a0, &b0)
            let heap0 = heapInUse()
            let rss0 = SystemMetrics.appMemoryMB()
            let t0 = CACurrentMediaTime()
            var firstToken: Double?
            let turns0 = pipeline.debugTurnsBegun
            if withLLM {
                let sentence = "The harbour master walked along the quay at dawn, counting the fishing boats as they slipped out past the lighthouse into the grey water, while gulls wheeled overhead and the tide pulled at the mooring ropes. "
                pipeline.debugInjectUtterance("Here is a long passage. " + String(repeating: sentence, count: 16) + " Now tell me in a few sentences what the harbour master was doing.")
            }
            // With the model the window is the turn itself, not a time: prefill runs until the first reply token, decode from there until
            // the turn has ended (the pipeline is back to listening/idle after a turn begun since the inject). `timeout` (default 60 s) is a
            // stall allowance, not a total: the wait fails only when no work advanced for that long (as `timeline_turn`).
            let stall = (args["timeout"] as? Double) ?? 60
            var seen = (WorkProgress.value, 0, 0, turns0)
            var lastMove = t0
            while withLLM || CACurrentMediaTime() - t0 < seconds {
                try await Task.sleep(for: .milliseconds(40))
                if withLLM {
                    if firstToken == nil, !pipeline.currentResponse.isEmpty { firstToken = CACurrentMediaTime() }
                    if pipeline.debugTurnsBegun > turns0, pipeline.state == .listening || pipeline.state == .idle { break }
                    let now = (WorkProgress.value, pipeline.currentResponse.count, pipeline.conversationHistory.count, pipeline.debugTurnsBegun)
                    if now != seen { seen = now; lastMove = CACurrentMediaTime() }
                    if CACurrentMediaTime() - lastMove > stall { throw HarnessError("fps: nothing advanced for \(Int(stall)) s: state=\(pipeline.state)") }
                }
            }
            let t1 = CACurrentMediaTime()
            let ts = stats.timestamps()
            var a1: Int64 = 0, b1: Int64 = 0
            VLAllocCountRead(&a1, &b1)
            let heap1 = heapInUse()

            let frames = max(stats.count, 1)
            let perFrame = Double(a1 - a0) / Double(frames)
            let basePerFrame = Double(ba) / Double(max(baseFrames, 1))
            var out: [String: Any] = [
                "config": Harness.buildConfig, "seconds": seconds, "withLLM": withLLM,
                "allocsPerFrame": perFrame, "baselineAllocsPerFrame": basePerFrame,
                "bytesPerFrame": Double(b1 - b0) / Double(frames), "baselineBytesPerFrame": Double(bb) / Double(max(baseFrames, 1)),
                "heapGrowthKB": (heap1 - heap0) / 1024, "rssGrowthMB": SystemMetrics.appMemoryMB() - rss0,
                "cpuPercent": SystemMetrics.appCPUPercent(),
                "thermal": ProcessInfo.processInfo.thermalState.rawValue,
            ]
            let whole = FaceFrameStats.window(ts, from: t0, to: t1)
            for (k, v) in whole.json { out[k] = v }
            if withLLM {
                let split = firstToken ?? t1
                out["prefill"] = FaceFrameStats.window(ts, from: t0, to: split).json
                out["decode"] = FaceFrameStats.window(ts, from: split, to: t1).json
                out["firstTokenAfterS"] = (firstToken ?? t1) - t0
                out["gotFirstToken"] = firstToken != nil
            }
            return out
        }
    }

    private static func heapInUse() -> Int {
        var st = malloc_statistics_t()
        malloc_zone_statistics(nil, &st)
        return Int(st.size_in_use)
    }

    /// RGBA8 copy of a CGImage for pixel reads.
    struct Pixels {
        let width: Int, height: Int
        fileprivate let data: [UInt8]
        init(_ cg: CGImage) {
            width = cg.width; height = cg.height
            var buf = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            buf.withUnsafeMutableBytes { raw in
                let c = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                c?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            }
            data = buf
        }
        func hex(_ x: Int, _ y: Int) -> String {
            let i = (y * width + x) * 4
            return String(format: "#%02X%02X%02X", data[i], data[i + 1], data[i + 2])
        }
        /// Root-mean-square difference of the RGB channels (0...1) inside `r`.
        func rmse(_ o: Pixels, _ r: CGRect) -> Double {
            let x0 = max(Int(r.minX), 0), x1 = min(Int(r.maxX), width, o.width), y0 = max(Int(r.minY), 0), y1 = min(Int(r.maxY), height, o.height)
            guard x0 < x1, y0 < y1 else { return 0 }
            var sum = 0.0, n = 0.0
            for y in y0..<y1 { for x in x0..<x1 {
                let i = (y * width + x) * 4, j = (y * o.width + x) * 4
                for c in 0..<3 { let d = (Double(data[i + c]) - Double(o.data[j + c])) / 255; sum += d * d; n += 1 }
            } }
            return n > 0 ? (sum / n).squareRoot() : 0
        }
        func meanLuminance(_ r: CGRect) -> Double {
            let x0 = max(Int(r.minX), 0), x1 = min(Int(r.maxX), width), y0 = max(Int(r.minY), 0), y1 = min(Int(r.maxY), height)
            guard x0 < x1, y0 < y1 else { return 0 }
            var sum = 0.0, n = 0.0
            for y in y0..<y1 { for x in x0..<x1 {
                let i = (y * width + x) * 4
                sum += 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2]); n += 1
            } }
            return n > 0 ? sum / n / 255 : 0
        }
    }
}
#endif
