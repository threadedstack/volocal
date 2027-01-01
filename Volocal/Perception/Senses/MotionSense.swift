import CoreMotion
import Foundation

/// `motion`: what the body is doing (still, walking, running, cycling, driving) and the steps so far today (CoreMotion).
@MainActor
final class MotionSense: PerceptionSense {
    let word = "motion"
    private(set) var access = SenseAccess()
    private let activities = CMMotionActivityManager()
    private let pedometer = CMPedometer()
    private var write: (@MainActor (String) -> Void)?
    private var activity: SenseWording.Activity?
    private var steps: Int?
    /// The activity changed (a glance is taken).
    var onActivityChange: (() -> Void)?

    func requestAccess() async {
        guard CMMotionActivityManager.isActivityAvailable() else { access = .unavailable("no motion coprocessor"); return }
        if CMMotionActivityManager.authorizationStatus() == .notDetermined {
            // A query is what shows the prompt.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                activities.queryActivityStarting(from: Date().addingTimeInterval(-60), to: Date(), to: .main) { _, _ in c.resume() }
            }
        }
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized: access = .granted
        case .denied: access = .denied("motion access is off for Volocal")
        case .restricted: access = .denied("motion access is restricted")
        default: access = SenseAccess()
        }
    }

    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        guard access.state == .granted else { return }
        activities.startActivityUpdates(to: .main) { [weak self] a in
            guard let a else { return }
            MainActor.assumeIsolated { self?.handle(a) }
        }
        if CMPedometer.isStepCountingAvailable() {
            pedometer.startUpdates(from: Calendar.current.startOfDay(for: Date())) { [weak self] data, _ in
                guard let n = data?.numberOfSteps.intValue else { return }
                Task { @MainActor in self?.steps = n; self?.publish() }
            }
        }
    }
    func stop() { activities.stopActivityUpdates(); pedometer.stopUpdates(); write = nil }

    /// The pedometer's total restarts at midnight.
    func refresh() {
        guard access.state == .granted, CMPedometer.isStepCountingAvailable() else { return }
        pedometer.queryPedometerData(from: Calendar.current.startOfDay(for: Date()), to: Date()) { [weak self] data, _ in
            guard let n = data?.numberOfSteps.intValue else { return }
            Task { @MainActor in self?.steps = n; self?.publish() }
        }
    }

    private func handle(_ a: CMMotionActivity) {
        let now: SenseWording.Activity? = a.automotive ? .driving : a.cycling ? .cycling : a.running ? .running : a.walking ? .walking : a.stationary ? .still : nil
        guard let now, now != activity else { return }
        activity = now
        publish()
        onActivityChange?()
    }
    private func publish() { write?(SenseWording.motion(activity, steps: steps)) }
}
