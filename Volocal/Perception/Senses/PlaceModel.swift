import Foundation

/// The places the phone has been, learned from where it is: home is where it spends the night, work where it spends weekday daytime
/// (spec section K, sense `location`). Pure and persisted by the location sense.
struct PlaceModel: Codable, Equatable, Sendable {
    struct Sample: Codable, Equatable, Sendable {
        var lat: Double
        var lon: Double
        var at: Date
    }
    enum Kind: Equatable, Sendable { case home, work, other }

    var samples: [Sample] = []
    /// Two fixes this close (metres) are the same place.
    static let radius = 150.0
    /// Fixes kept: the newest.
    static let capacity = 400
    /// Night fixes (midnight to 6 am) needed before a place is home; weekday-daytime fixes (10 am to 4 pm) before it is work.
    static let homeFixes = 2
    static let workFixes = 3

    mutating func add(lat: Double, lon: Double, at: Date, tz: TimeZone = .current) {
        guard Self.isNight(at, tz) || Self.isWorkHours(at, tz) else { return }
        if let last = samples.last, Self.distance(last.lat, last.lon, lat, lon) < 30, at.timeIntervalSince(last.at) < 1800 { return }
        samples.append(Sample(lat: lat, lon: lon, at: at))
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
    }

    /// The phone stayed here from `from` to `to` (a visit): a fix for each hour of it, so a night at home counts as a night.
    mutating func addSpan(lat: Double, lon: Double, from: Date, to: Date, now: Date = Date(), tz: TimeZone = .current) {
        var t = from
        var n = 0
        while t <= min(to, now), n < 96 { add(lat: lat, lon: lon, at: t, tz: tz); t = t.addingTimeInterval(3600); n += 1 }
    }

    func home(tz: TimeZone = .current) -> (lat: Double, lon: Double)? {
        Self.densest(samples.filter { Self.isNight($0.at, tz) }, atLeast: Self.homeFixes)
    }
    func work(tz: TimeZone = .current) -> (lat: Double, lon: Double)? {
        let home = self.home(tz: tz)
        let day = samples.filter { Self.isWorkHours($0.at, tz) }
        let away = day.filter { s in home.map { Self.distance(s.lat, s.lon, $0.lat, $0.lon) > Self.radius } ?? true }
        return Self.densest(away, atLeast: Self.workFixes)
    }
    func kind(lat: Double, lon: Double, tz: TimeZone = .current) -> Kind {
        if let h = home(tz: tz), Self.distance(lat, lon, h.lat, h.lon) <= Self.radius { return .home }
        if let w = work(tz: tz), Self.distance(lat, lon, w.lat, w.lon) <= Self.radius { return .work }
        return .other
    }

    static func isNight(_ d: Date, _ tz: TimeZone) -> Bool { (0..<6).contains(cal(tz).component(.hour, from: d)) }
    static func isWorkHours(_ d: Date, _ tz: TimeZone) -> Bool {
        let c = cal(tz), wd = c.component(.weekday, from: d)
        return (2...6).contains(wd) && (10..<16).contains(c.component(.hour, from: d))
    }
    private static func cal(_ tz: TimeZone) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = tz; return c }

    /// The fix with the most other fixes within the radius, when it has at least `atLeast` of them (itself included).
    private static func densest(_ s: [Sample], atLeast: Int) -> (lat: Double, lon: Double)? {
        var best: (Sample, Int)?
        for a in s {
            let n = s.reduce(0) { $0 + (distance(a.lat, a.lon, $1.lat, $1.lon) <= radius ? 1 : 0) }
            if n > (best?.1 ?? 0) { best = (a, n) }
        }
        guard let (c, n) = best, n >= atLeast else { return nil }
        return (c.lat, c.lon)
    }

    /// Metres between two points (haversine).
    static func distance(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6_371_000.0, p = Double.pi / 180
        let dLat = (lat2 - lat1) * p, dLon = (lon2 - lon1) * p
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1 * p) * cos(lat2 * p) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, sqrt(a)))
    }
}
