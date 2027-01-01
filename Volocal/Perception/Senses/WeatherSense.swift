import CoreLocation
import Foundation
import WeatherKit

private let logger = VLog.logger("perception")

/// `weather`: the temperature, the sky, and the sun's light where the phone is (WeatherKit; needs the WeatherKit entitlement and the phone's position).
@MainActor
final class WeatherSense: PerceptionSense {
    let word = "weather"
    private(set) var access = SenseAccess()
    private var write: (@MainActor (String) -> Void)?
    private var location: CLLocation?
    private var asked: Date?
    private var task: Task<Void, Never>?
    /// The weather is asked again when it is this old (WeatherKit has a quota; a change in the weather is slow).
    static let maxAge: TimeInterval = 900

    func requestAccess() async { access = .granted }   // WeatherKit asks the user for nothing; the entitlement is the permission.

    func start(write: @escaping @MainActor (String) -> Void) { self.write = write; refresh() }
    func stop() { task?.cancel(); write = nil }

    func moved(to l: CLLocation) {
        let far = location.map { $0.distance(from: l) > 5000 } ?? true
        location = l
        if far { asked = nil }
        refresh()
    }

    func refresh() {
        guard write != nil, let l = location, task == nil else { return }
        if let a = asked, Date().timeIntervalSince(a) < Self.maxAge { return }
        task = Task { @MainActor [weak self] in
            defer { self?.task = nil }
            do {
                let (current, daily) = try await WeatherService.shared.weather(for: l, including: .current, .daily)
                guard let self else { return }
                self.asked = Date()
                let today = daily.forecast.first
                let useF = Locale.current.measurementSystem == .us
                self.access = .granted
                self.write?(SenseWording.weather(tempC: current.temperature.converted(to: .celsius).value, fahrenheit: useF,
                                                 condition: current.condition.description, sunrise: today?.sun.sunrise, sunset: today?.sun.sunset,
                                                 now: Date()))
            } catch is CancellationError {
            } catch {
                logger.error("[perception] weather failed: \(error.localizedDescription)")
                self?.asked = Date()   // not asked again before the next period: the quota is not spent on a failing request
                self?.access = .unavailable("WeatherKit: \(error.localizedDescription)")
            }
        }
    }
}
