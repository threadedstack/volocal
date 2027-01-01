import CoreLocation
import Foundation

private let logger = VLog.logger("perception")

/// `location`: significant location changes and visits, with home and work learned from where the phone is at night and on weekdays
/// (`PlaceModel`). Also the position the weather is asked for.
@MainActor
final class LocationSense: NSObject, PerceptionSense, CLLocationManagerDelegate {
    let word = "location"
    private(set) var access = SenseAccess()
    private let manager = CLLocationManager()
    private var write: (@MainActor (String) -> Void)?
    private var authWaiters: [CheckedContinuation<Void, Never>] = []
    private var model: PlaceModel
    private var anchor: (lat: Double, lon: Double, since: Date)?
    private var town: String?
    private let geocoder = CLGeocoder()
    private var geocodedAnchor: (Double, Double)?
    static let key = "perception.places"
    private(set) var last: CLLocation?
    /// The phone moved to a new fix (the weather asks again).
    var onLocation: ((CLLocation) -> Void)?
    /// Whether the phone is at home now.
    private(set) var atHome = false
    /// A place change is written at once; set by the orchestrator to learn the home Wi-Fi.
    var onPlaceKind: ((PlaceModel.Kind) -> Void)?

    override init() {
        if let d = UserDefaults.standard.data(forKey: Self.key), let m = try? JSONDecoder().decode(PlaceModel.self, from: d) { model = m } else { model = PlaceModel() }
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 100
        updateAccess()
    }

    private func updateAccess() {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: access = .granted
        case .denied: access = .denied("location access is off for Volocal")
        case .restricted: access = .denied("location access is restricted")
        default: access = SenseAccess()
        }
    }

    func requestAccess() async {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { c in authWaiters.append(c); manager.requestWhenInUseAuthorization() }
        }
        updateAccess()
        // Significant changes and visits reach an app that is not in front only with Always; the system shows that question when it chooses.
        if manager.authorizationStatus == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
    }

    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        guard access.state == .granted else { return }
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
        manager.requestLocation()
        if let l = manager.location { handle(lat: l.coordinate.latitude, lon: l.coordinate.longitude, at: l.timestamp, location: l, span: nil) }
    }
    func stop() {
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopMonitoringVisits()
        write = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.updateAccess()
            let w = self.authWaiters; self.authWaiters = []
            for c in w { c.resume() }
            if self.access.state == .granted, self.write != nil { self.start(write: self.write!) }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        Task { @MainActor in self.handle(lat: l.coordinate.latitude, lon: l.coordinate.longitude, at: l.timestamp, location: l, span: nil) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let c = visit.coordinate, arrival = visit.arrivalDate, departure = visit.departureDate
        Task { @MainActor in
            let from = arrival == .distantPast ? Date() : arrival
            self.handle(lat: c.latitude, lon: c.longitude, at: from, location: CLLocation(latitude: c.latitude, longitude: c.longitude), span: (from, departure))
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        logger.error("[perception] location failed: \(error.localizedDescription)")
    }

    /// The phone has not moved since the anchor: the place is learned from where it spends the time (the system sends nothing while it stays).
    func refresh() {
        guard let a = anchor else { return }
        model.add(lat: a.lat, lon: a.lon, at: Date())
        persist()
    }
    private func persist() { if let d = try? JSONEncoder().encode(model) { UserDefaults.standard.set(d, forKey: Self.key) } }
    /// Forgets the places learned and where the phone is (a fresh install's state; the harness `phone_reset`).
    func forget() { model = PlaceModel(); anchor = nil; town = nil; geocodedAnchor = nil; atHome = false; UserDefaults.standard.removeObject(forKey: Self.key) }

    private func handle(lat: Double, lon: Double, at: Date, location: CLLocation, span: (Date, Date)?) {
        last = location
        if let span { model.addSpan(lat: lat, lon: lon, from: span.0, to: span.1) } else { model.add(lat: lat, lon: lon, at: at) }
        persist()
        // A visit that has ended only teaches the places: the phone is not there now.
        if let span, span.1 != .distantFuture { return }
        if let a = anchor, PlaceModel.distance(a.lat, a.lon, lat, lon) <= PlaceModel.radius {
            // Still there; a visit that began earlier moves the start back.
            if at < a.since { anchor?.since = at }
        } else {
            anchor = (lat, lon, min(at, Date()))
            town = nil
        }
        let kind = model.kind(lat: lat, lon: lon)
        atHome = kind == .home
        onPlaceKind?(kind)
        onLocation?(location)
        if kind == .other, geocodedAnchor?.0 != anchor?.lat || geocodedAnchor?.1 != anchor?.lon {
            geocodedAnchor = anchor.map { ($0.lat, $0.lon) }
            geocoder.cancelGeocode()
            geocoder.reverseGeocodeLocation(location) { [weak self] marks, _ in
                let name = marks?.first?.locality
                Task { @MainActor in self?.town = name; self?.publish() }
            }
        }
        publish()
    }

    private func publish() {
        guard let a = anchor else { return }
        let kind = model.kind(lat: a.lat, lon: a.lon)
        let place: SenseWording.Place = kind == .home ? .home : kind == .work ? .work : .other(town: town)
        write?(SenseWording.location(place, since: a.since, now: Date()))
    }
}
