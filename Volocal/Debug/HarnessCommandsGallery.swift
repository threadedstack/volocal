#if DEBUG
import SwiftUI
import UIKit

/// F07 harness: `open_gallery`, `gallery_cycle`, and the `gallery` state section.
@MainActor
enum HarnessCommandsGallery {
    static func install() {
        let h = Harness.shared
        let holder = FaceController.shared
        let gallery = MoodGalleryState.shared

        h.registerState("gallery") {
            ["presented": gallery.isPresented, "selected": gallery.selected.rawValue, "intensity": gallery.intensity,
             "playing": gallery.playing, "moodCount": Mood.allCases.count] as [String: Any]
        }

        // `open_gallery{}`: present the gallery full-screen from the root (no Settings tab involved).
        h.register("open_gallery") { _ in
            guard FaceHomeState.shared.faceOnScreen else { throw HarnessError("open_gallery needs the face showing") }
            if SettingsSheetState.shared.isPresented {
                SettingsSheetState.shared.close()
                try await Task.sleep(for: .milliseconds(700))
            }
            gallery.present()
            try await Task.sleep(for: .milliseconds(800))
            return ["ok": true, "presented": gallery.isPresented, "selected": gallery.selected.rawValue] as [String: Any]
        }

        // `gallery_cycle{from?,to?,intensities?,dwellMs?,noiseFloor?}`: clears the overlays, freezes the face clock,
        // and for each mood (canonical order, `from`...`to`) x intensity puts the live face in exactly that pose and
        // saves the screen to `harness/outbox/gallery/<mood>-<n>.png`. With `noiseFloor`, also saves two captures of
        // the same pose with another mood in between (`noise-a.png`, `noise-b.png`): their difference is the
        // measurement noise `scripts/face-diff.sh` calibrates its thresholds against.
        h.register("gallery_cycle") { args in
            guard FaceHomeState.shared.faceOnScreen else { throw HarnessError("gallery_cycle needs the face showing") }
            let all = Mood.allCases
            func pick(_ key: String, _ fallback: Int) throws -> Int {
                guard let w = args[key] as? String else { return fallback }
                guard let m = Mood.resolveExact(w), let i = all.firstIndex(of: m) else { throw HarnessError("unknown mood in \(key): \(w)") }
                return i
            }
            let lo = try pick("from", 0), hi = try pick("to", all.count - 1)
            guard lo <= hi else { throw HarnessError("from must not come after to") }
            let intensities = ((args["intensities"] as? [Any]) ?? [1, 2, 3]).compactMap { ($0 as? Int) ?? ($0 as? Double).map(Int.init) }
                .filter { (1...3).contains($0) }
            guard !intensities.isEmpty else { throw HarnessError("intensities must contain 1, 2 or 3") }
            let dwell = min(max((args["dwellMs"] as? Int) ?? Int((args["dwellMs"] as? Double) ?? 900), 200), 5000)

            // The captures are of the face screen itself: gallery, settings and drawer out of the way.
            gallery.dismiss()
            if SettingsSheetState.shared.isPresented { SettingsSheetState.shared.close() }
            if FaceHomeState.shared.drawerVisible { FaceHomeState.shared.toggleDrawer() }
            try await Task.sleep(for: .milliseconds(900))

            let dir = h.outbox.appendingPathComponent("gallery", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            let savedMood = holder.mood, savedIntensity = holder.intensity
            holder.frozenNow = Date().timeIntervalSinceReferenceDate
            defer {
                holder.frozenNow = nil
                holder.apply(mood: savedMood, intensity: savedIntensity)
            }
            @MainActor func capture(_ file: String, mood: Mood, intensity: Int) async throws {
                holder.apply(mood: mood, intensity: intensity)
                holder.snap()
                try await Task.sleep(for: .milliseconds(dwell))
                guard let window = Harness.keyWindow() else { throw HarnessError("no key window") }
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                guard let png = image.pngData() else { throw HarnessError("png encode failed for \(file)") }
                try png.write(to: dir.appendingPathComponent(file), options: .atomic)
            }

            var files = [String]()
            for mood in all[lo...hi] {
                for n in intensities {
                    let f = "\(mood.rawValue)-\(n).png"
                    try await capture(f, mood: mood, intensity: n)
                    files.append(f)
                }
            }
            var out: [String: Any] = [:]
            if (args["noiseFloor"] as? Bool) == true {
                try await capture("noise-a.png", mood: .happy, intensity: 2)
                try await capture("noise-other.png", mood: .angry, intensity: 3)
                try await capture("noise-b.png", mood: .happy, intensity: 2)
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("noise-other.png"))
                out["noise"] = ["noise-a.png", "noise-b.png"]
            }
            VLog.logger("gallery").info("[gallery] done count=\(files.count)")
            out["count"] = files.count
            out["dir"] = "Documents/harness/outbox/gallery"
            out["files"] = files
            return out
        }
    }
}
#endif
