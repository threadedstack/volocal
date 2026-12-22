import Combine
import UIKit

private let logger = VLog.logger("ui")

extension OrientationLock {
    /// The interface orientations the app allows under this lock.
    var mask: UIInterfaceOrientationMask {
        switch self {
        case .auto: return .allButUpsideDown
        case .portrait: return .portrait
        case .landscape: return .landscape
        }
    }
}

/// F08: holds the whole app to the orientation lock in Settings > Face. The app delegate answers UIKit's "which
/// orientations are allowed" from the setting (that also decides how the first scene comes up), and a change of
/// the setting is pushed to every window scene at once.
@MainActor
enum OrientationController {
    private static var subscription: AnyCancellable?

    /// Hosted unit tests never build the settings store.
    private static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.arguments.contains("-VolocalTestHost")

    static var lock: OrientationLock { isTestHost ? .auto : SettingsStore.shared.face.orientation }
    static var mask: UIInterfaceOrientationMask { lock.mask }

    static func start() {
        guard !isTestHost, subscription == nil else { return }
        subscription = SettingsStore.shared.$face.map(\.orientation).removeDuplicates().dropFirst()
            // `@Published` fires before the store holds the new value; apply on the next main-queue turn.
            .receive(on: DispatchQueue.main)
            .sink { _ in apply() }
    }

    private static var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }

    /// Makes UIKit re-read the allowed orientations (for the root and everything presented over it) and, under a
    /// lock, turns the interface to it. Auto leaves the interface as it is until the phone is turned.
    static func apply() {
        let lock = lock
        logger.info("[ui] orientationLock=\(lock.rawValue)")
        for scene in scenes {
            refresh(scene)
            if lock != .auto { turn(scene, to: lock.mask) }
        }
    }

    /// Turns the interface the way a turn of the phone does (harness `rotate`). False when the lock excludes it.
    static func request(landscape: Bool) -> Bool {
        let wanted: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        guard !mask.intersection(wanted).isEmpty else { return false }
        for scene in scenes { turn(scene, to: wanted) }
        return true
    }

    private static func refresh(_ scene: UIWindowScene) {
        for window in scene.windows {
            var vc = window.rootViewController
            while let c = vc {
                c.setNeedsUpdateOfSupportedInterfaceOrientations()
                vc = c.presentedViewController
            }
        }
    }

    private static func turn(_ scene: UIWindowScene, to mask: UIInterfaceOrientationMask) {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            logger.error("[ui] orientation request failed: \(error.localizedDescription)")
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        OrientationController.start()
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationController.mask
    }
}
