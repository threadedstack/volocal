import Foundation
import HealthKit

private let logger = VLog.logger("perception")

/// `health`: last night's sleep, the latest heart rate and today's workout (HealthKit, read only). HealthKit does not say whether a read was
/// refused (an empty answer is the same), so the access here is the prompt having been answered.
@MainActor
final class HealthSense: PerceptionSense {
    let word = "health"
    private(set) var access = SenseAccess()
    private let store = HKHealthStore()
    private var write: (@MainActor (String) -> Void)?
    private var asked: Date?
    private var busy = false
    /// Health data changes slowly and is read through queries: read it again when it is this old.
    static let maxAge: TimeInterval = 600

    private static var readTypes: Set<HKObjectType> {
        var s: Set<HKObjectType> = [HKObjectType.workoutType()]
        if let t = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { s.insert(t) }
        if let t = HKObjectType.quantityType(forIdentifier: .heartRate) { s.insert(t) }
        return s
    }

    func requestAccess() async {
        guard HKHealthStore.isHealthDataAvailable() else { access = .unavailable("Health data is not available on this device"); return }
        do { try await store.requestAuthorization(toShare: [], read: Self.readTypes); access = .granted }
        catch { access = .unavailable("HealthKit refused the request (the app needs the HealthKit capability in its provisioning profile): \(error.localizedDescription)") }
    }

    func start(write: @escaping @MainActor (String) -> Void) { self.write = write; asked = nil; refresh() }
    func stop() { write = nil }

    func refresh() {
        guard write != nil, access.state == .granted, !busy else { return }
        if let a = asked, Date().timeIntervalSince(a) < Self.maxAge { return }
        busy = true
        Task { @MainActor in
            defer { self.busy = false }
            let now = Date(), cal = Calendar.current
            let dayStart = cal.startOfDay(for: now)
            async let sleep = self.sleepMinutes(since: dayStart.addingTimeInterval(-6 * 3600))
            async let heart = self.heartRate(since: now.addingTimeInterval(-3600))
            async let workout = self.workout(since: dayStart)
            do {
                let (s, h, w) = try await (sleep, heart, workout)
                self.asked = Date()
                self.write?(SenseWording.health(sleepMinutes: s, heartRate: h, workout: w))
            } catch {
                // A refused read (the phone is locked: its data is sealed) writes nothing and is asked again at the next tick.
                logger.error("[perception] health read failed: \(error.localizedDescription)")
            }
        }
    }

    private func samples(_ type: HKSampleType, since: Date, limit: Int = HKObjectQueryNoLimit, newestFirst: Bool = false) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { c in
            let q = HKSampleQuery(sampleType: type, predicate: HKQuery.predicateForSamples(withStart: since, end: nil), limit: limit,
                                  sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: !newestFirst)]) { _, s, e in
                if let e { c.resume(throwing: e) } else { c.resume(returning: s ?? []) }
            }
            store.execute(q)
        }
    }

    /// The time asleep in the night that ended today: asleep stages from six hours before midnight, summed without overlap.
    private func sleepMinutes(since: Date) async throws -> Int? {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        let asleep: Set<Int> = [HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                                HKCategoryValueSleepAnalysis.asleepDeep.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue]
        let spans = (try await samples(type, since: since)).compactMap { $0 as? HKCategorySample }.filter { asleep.contains($0.value) }
            .map { ($0.startDate, $0.endDate) }.sorted { $0.0 < $1.0 }
        var total = 0.0, end = Date.distantPast
        for (a, b) in spans { let s = max(a, end); if b > s { total += b.timeIntervalSince(s) }; end = max(end, b) }
        return total > 0 ? Int(total / 60) : nil
    }
    private func heartRate(since: Date) async throws -> Int? {
        guard let type = HKObjectType.quantityType(forIdentifier: .heartRate),
              let s = (try await samples(type, since: since, limit: 1, newestFirst: true)).first as? HKQuantitySample else { return nil }
        return Int(s.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())).rounded())
    }
    private func workout(since: Date) async throws -> String? {
        guard let w = (try await samples(HKObjectType.workoutType(), since: since, limit: 1, newestFirst: true)).first as? HKWorkout else { return nil }
        return "\(Self.name(w.workoutActivityType)) \(SituationReport.elapsed(w.duration))"
    }
    static func name(_ t: HKWorkoutActivityType) -> String {
        switch t {
        case .running: return "Running"
        case .walking: return "Walking"
        case .cycling: return "Cycling"
        case .swimming: return "Swimming"
        case .hiking: return "Hiking"
        case .yoga: return "Yoga"
        case .functionalStrengthTraining, .traditionalStrengthTraining: return "Strength training"
        case .highIntensityIntervalTraining: return "Interval training"
        case .elliptical: return "Elliptical"
        case .rowing: return "Rowing"
        default: return "Workout"
        }
    }
}
