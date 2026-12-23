import SwiftUI
import UIKit

/// Scene transitions and the keep-awake switch (F06). Counters persist across launches (UserDefaults) and are
/// written to the file log with every transition, so a pulled log shows `backgroundCount`/`foregroundCount`.
@MainActor
final class SceneTracker {
    static let shared = SceneTracker()
    private let logger = VLog.logger("ui")
    private let defaults = UserDefaults.standard
    private var wasBackground = false
    private(set) var awakeHolders: Set<AwakeHolder> = []
    private let setIdleTimerDisabled: (Bool) -> Void

    init(setIdleTimerDisabled: @escaping (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }) {
        self.setIdleTimerDisabled = setIdleTimerDisabled
    }

    var backgroundCount: Int { defaults.integer(forKey: "ui.backgroundCount") }
    var foregroundCount: Int { defaults.integer(forKey: "ui.foregroundCount") }

    func handle(_ phase: ScenePhase) {
        switch phase {
        case .background:
            wasBackground = true
            CameraService.shared.setForeground(false)
            defaults.set(backgroundCount + 1, forKey: "ui.backgroundCount")
            logger.info("[ui] scene background backgroundCount=\(backgroundCount) foregroundCount=\(foregroundCount)")
        case .active:
            CameraService.shared.setForeground(true)
            if wasBackground {
                wasBackground = false
                defaults.set(foregroundCount + 1, forKey: "ui.foregroundCount")
            }
            logger.info("[ui] scene active backgroundCount=\(backgroundCount) foregroundCount=\(foregroundCount)")
        case .inactive:
            logger.info("[ui] scene inactive")
        @unknown default:
            break
        }
    }

    /// Who keeps the phone awake. `UIApplication.isIdleTimerDisabled` is on while anyone does, so a download that
    /// ends never lets the phone lock under the face.
    enum AwakeHolder: String { case face, download, harness }

    /// The face's hold, with a log line per switch.
    func keepAwake(_ on: Bool) {
        keepAwake(on, for: .face)
        logger.info("[ui] keepAwake=\(on ? "on" : "off")")
    }

    func keepAwake(_ on: Bool, for holder: AwakeHolder) {
        if on { awakeHolders.insert(holder) } else { awakeHolders.remove(holder) }
        setIdleTimerDisabled(!awakeHolders.isEmpty)
    }
}
