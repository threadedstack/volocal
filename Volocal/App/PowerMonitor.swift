import Foundation

private let logger = VLog.logger("power")

/// Low Power Mode, observed (context plan 4.5): while it is on, idle work pauses and nothing new starts.
@MainActor
final class PowerMonitor: ObservableObject {
    static let shared = PowerMonitor()

    @Published private(set) var isLowPower = false
    /// Called after `isLowPower` changed.
    var onChange: (() -> Void)?

    private let processInfo: ProcessInfo
    private var systemLowPower: Bool
    private var forced: Bool?
    private var observer: NSObjectProtocol?

    init(processInfo: ProcessInfo = .processInfo, observe: Bool = true, initialSystemValue: Bool? = nil) {
        self.processInfo = processInfo
        systemLowPower = initialSystemValue ?? Self.hostValue(processInfo)
        isLowPower = systemLowPower
        guard observe else { return }
        observer = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemChanged() }
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    /// The system value, except in the unit-test host, which must not depend on the phone's battery setting.
    private static func hostValue(_ p: ProcessInfo) -> Bool {
        #if DEBUG
        if Harness.isTestHost { return false }
        #endif
        return p.isLowPowerModeEnabled
    }

    func systemChanged() { setSystemValue(Self.hostValue(processInfo)) }

    /// Feeds a system value directly (unit tests; the notification path calls `systemChanged`).
    func setSystemValue(_ on: Bool) {
        systemLowPower = on
        recompute(source: forced == nil ? "system" : "system-ignored")
    }

    /// DEBUG/test override; nil returns to the real system value.
    func force(_ on: Bool?) {
        forced = on
        recompute(source: on == nil ? "cleared" : "forced")
    }

    private func recompute(source: String) {
        let now = forced ?? systemLowPower
        guard now != isLowPower else { return }
        isLowPower = now
        logger.info("[power] low_power=\(now) source=\(source)")
        onChange?()
    }

    var json: [String: Any] { ["lowPower": isLowPower, "system": systemLowPower, "forced": forced.map { $0 as Any } ?? NSNull()] }
}
