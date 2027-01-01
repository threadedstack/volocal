import Foundation

/// The words each sense writes into the store (spec section K, the senses table): short, plain, one line, the same shape every time, so the
/// report reads alike from one day to the next. Pure functions of what the phone measured; the providers measure and call these.
enum SenseWording {
    /// Where the phone is, `home since 5:30 pm`, `work since 9:02 am`, `out in Portland since 2:10 pm`. `since` is shown the way the report shows
    /// a time (`yesterday 11:40 pm` for the day before).
    enum Place: Equatable, Sendable {
        case home, work
        /// Neither: the town the phone is in when it is known.
        case other(town: String?)
    }
    static func location(_ place: Place, since: Date, now: Date, tz: TimeZone = .current) -> String {
        let at = SituationReport.stamp(since, now: now, tz)
        switch place {
        case .home: return "home since \(at)"
        case .work: return "work since \(at)"
        case .other(let town?) where !town.isEmpty: return "out in \(town) since \(at)"
        case .other: return "out since \(at)"
        }
    }

    /// One calendar event or reminder as the calendar provider read it.
    struct CalendarItem: Equatable, Sendable {
        var title: String
        var start: Date
        var end: Date
        var allDay = false
    }
    /// What is on now and next: `now Standup until 10:30 am; next 2:00 pm Dentist`, `nothing else today; tomorrow 9:00 am Dentist`,
    /// `nothing today`. Reminders that are due today or overdue follow as `reminders: Call mom 5:00 pm, Buy milk`.
    static func calendar(now: Date, events: [CalendarItem], reminders: [CalendarItem] = [], tz: TimeZone = .current) -> String {
        let cal = gregorian(tz)
        let sorted = events.sorted { $0.start < $1.start }
        func today(_ d: Date) -> Bool { cal.isDate(d, inSameDayAs: now) }
        let allDay = sorted.filter { $0.allDay && ($0.start <= now && now < $0.end) }
        let timed = sorted.filter { !$0.allDay }
        let current = timed.filter { $0.start <= now && now < $0.end }
        let later = timed.filter { $0.start > now }
        let laterToday = later.filter { today($0.start) }
        let beyond = later.first { !today($0.start) }
        var parts: [String] = []
        if !allDay.isEmpty { parts.append("all day " + allDay.map { title($0.title) }.joined(separator: ", ")) }
        if !current.isEmpty {
            parts.append("now " + current.map { "\(title($0.title)) until \(SituationReport.clock($0.end, tz))" }.joined(separator: ", "))
        }
        if !laterToday.isEmpty {
            parts.append("next " + laterToday.prefix(2).map { "\(SituationReport.clock($0.start, tz)) \(title($0.title))" }.joined(separator: ", "))
        } else if current.isEmpty && allDay.isEmpty {
            let hadToday = timed.contains { today($0.start) }
            parts.append(hadToday ? "nothing else today" : "nothing today")
        } else {
            parts.append("nothing else today")
        }
        if let b = beyond { parts.append("\(dayWord(b.start, now: now, tz: tz)) \(SituationReport.clock(b.start, tz)) \(title(b.title))") }
        let due = reminders.sorted { $0.start < $1.start }
        if !due.isEmpty {
            parts.append("reminders: " + due.prefix(3).map { r in
                r.allDay ? title(r.title) : "\(title(r.title)) \(SituationReport.stamp(r.start, now: now, tz))"
            }.joined(separator: ", "))
        }
        return parts.joined(separator: "; ")
    }
    /// `tomorrow`, a weekday inside the next week, else the date.
    static func dayWord(_ d: Date, now: Date, tz: TimeZone) -> String {
        let cal = gregorian(tz)
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: d)).day ?? 0
        if days == 1 { return "tomorrow" }
        if days > 1 && days < 7 { return SituationReport.weekday(d, tz) }
        return SituationReport.day(d, tz)
    }
    private static func title(_ t: String) -> String {
        let one = SituationReport.oneLine(t)
        return one.count > 60 ? String(one.prefix(60)) + "…" : one
    }

    /// What the body is doing, `still, 6,200 steps today`. The steps are rounded down to 100. Either part may be unknown.
    enum Activity: String, Sendable { case still, walking, running, cycling, driving }
    static func motion(_ activity: Activity?, steps: Int?) -> String {
        var parts: [String] = []
        if let a = activity { parts.append(a.rawValue) }
        if let s = steps { parts.append("\(grouped(s / 100 * 100)) steps today") }
        return parts.isEmpty ? "unknown" : parts.joined(separator: ", ")
    }
    static func grouped(_ n: Int) -> String {
        let s = String(abs(n)); var out = ""
        for (i, c) in s.reversed().enumerated() { if i > 0 && i % 3 == 0 { out.append(",") }; out.append(c) }
        return (n < 0 ? "-" : "") + String(out.reversed())
    }

    /// The phone itself, `screen off, charging, battery 80 %`, with `hot` when the system reports serious or critical heat. The battery is
    /// rounded to 5 so a reading is not rewritten every percent.
    static func phone(screenOn: Bool, charging: Bool, battery: Int?, hot: Bool = false) -> String {
        var parts = [screenOn ? "screen on" : "screen off", charging ? "charging" : "on battery"]
        if let b = battery { parts.append("battery \(min(100, max(0, Int((Double(b) / 5).rounded()) * 5))) %") }
        if hot { parts.append("hot") }
        return parts.joined(separator: ", ")
    }

    /// How the phone is connected, `home Wi-Fi, Mac reachable`, `Wi-Fi Cafe, Mac not reachable`, `cellular`, `offline`.
    enum Link: Equatable, Sendable {
        case wifi(name: String?, home: Bool), cellular, wired, offline
    }
    static func network(_ link: Link, macReachable: Bool?) -> String {
        var parts: [String]
        switch link {
        case .wifi(let name, let home): parts = [home ? "home Wi-Fi" : (name.map { "Wi-Fi \($0)" } ?? "Wi-Fi")]
        case .cellular: parts = ["cellular"]
        case .wired: parts = ["wired"]
        case .offline: return "offline"
        }
        if let m = macReachable { parts.append(m ? "Mac reachable" : "Mac not reachable") }
        return parts.joined(separator: ", ")
    }

    /// Where the sound goes, `phone speaker`, `headphones`, `car`, `Bluetooth Beats`. `port` is an `AVAudioSession.Port` raw value.
    static func audioRoute(port: String, name: String) -> String {
        switch port {
        case "Speaker": return "phone speaker"
        case "Receiver": return "phone earpiece"
        case "Headphones": return "headphones"
        case "CarAudio": return "car"
        case "BluetoothA2DPOutput", "BluetoothHFP", "BluetoothLE": return name.isEmpty ? "Bluetooth" : "Bluetooth \(name)"
        case "AirPlay": return name.isEmpty ? "AirPlay" : "AirPlay \(name)"
        case "HDMI": return "HDMI"
        case "USBAudio": return "USB audio"
        default: return name.isEmpty ? port : name
        }
    }

    /// The weather where the phone is, `2 °C, clear, dark since 4:48 pm`, `18 °C, partly cloudy, light until 8:12 pm`, `dark until 7:41 am`.
    static func weather(tempC: Double, fahrenheit: Bool, condition: String, sunrise: Date?, sunset: Date?, now: Date, tz: TimeZone = .current) -> String {
        let t = fahrenheit ? Int((tempC * 9 / 5 + 32).rounded()) : Int(tempC.rounded())
        var parts = ["\(t) °\(fahrenheit ? "F" : "C")", condition.lowercased()]
        if let rise = sunrise, let set = sunset {
            if now >= set { parts.append("dark since \(SituationReport.clock(set, tz))") }
            else if now < rise { parts.append("dark until \(SituationReport.clock(rise, tz))") }
            else { parts.append("light until \(SituationReport.clock(set, tz))") }
        }
        return parts.joined(separator: ", ")
    }

    /// The body, `slept 6 h 10 min last night`, `heart 72 bpm`, `workout today Running 30 min`. `nothing` when HealthKit has none of it.
    static func health(sleepMinutes: Int?, heartRate: Int?, workout: String?) -> String {
        var parts: [String] = []
        if let m = sleepMinutes, m > 0 { parts.append("slept \(SituationReport.elapsed(TimeInterval(m * 60))) last night") }
        if let h = heartRate { parts.append("heart \(h) bpm") }
        if let w = workout { parts.append("workout today \(SituationReport.oneLine(w))") }
        return parts.isEmpty ? "nothing" : parts.joined(separator: ", ")
    }

    static func focus(on: Bool) -> String { on ? "on" : "off" }

    /// What plays, `"Title" by Artist`, `paused "Title" by Artist`, or `nothing`.
    static func playing(title: String?, artist: String?, paused: Bool) -> String {
        guard let t = title, !t.isEmpty else { return "nothing" }
        var s = "\"\(SituationReport.oneLine(t))\""
        if let a = artist, !a.isEmpty { s += " by \(SituationReport.oneLine(a))" }
        return paused ? "paused " + s : s
    }

    /// `a photo was just taken` for the first minutes after a new photo, then `last photo taken at 6:41 pm`; `no new photos` when none today.
    static let photoFreshSeconds: TimeInterval = 300
    static func photos(lastTaken: Date?, now: Date, tz: TimeZone = .current) -> String {
        guard let t = lastTaken, t <= now, gregorian(tz).isDate(t, inSameDayAs: now) else { return "no new photos" }
        if now.timeIntervalSince(t) <= photoFreshSeconds { return "a photo was just taken" }
        return "last photo taken at \(SituationReport.clock(t, tz))"
    }

    /// Who an overheard line is from: `TV` when the sound scene says television or radio, `someone else` when it says more than one voice,
    /// else the user's name when the phone knows it, else `the user`. The phone cannot tell voices apart by itself, so every other human voice
    /// is the user.
    static func speaker(userName: String?, scene: String = "") -> String {
        let words = scene.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if words.contains("tv") || words.contains("radio") { return "TV" }
        if words.contains("several voices") || words.contains("two voices") { return "someone else" }
        let n = userName.map { SituationReport.oneLine($0) } ?? ""
        return n.isEmpty ? "the user" : n
    }

    /// The user's first name from the memory's facts: `my name is Lance`, `The user's name is Lance Tipton`, `call me Lance`.
    static func userName(fromFacts facts: [String]) -> String? {
        let patterns = ["(?i)\\bmy name(?:'s| is)\\s+([\\p{L}][\\p{L}'-]*)", "(?i)\\b(?:user|his|her|their)(?:'s)? name(?:'s| is)\\s+([\\p{L}][\\p{L}'-]*)",
                        "(?i)\\b(?:call me|i am called|i'm called)\\s+([\\p{L}][\\p{L}'-]*)"]
        for f in facts {
            for p in patterns {
                guard let re = try? NSRegularExpression(pattern: p), let m = re.firstMatch(in: f, range: NSRange(f.startIndex..., in: f)),
                      let r = Range(m.range(at: 1), in: f) else { continue }
                let w = String(f[r])
                if w.lowercased() == "is" || w.lowercased() == "not" { continue }
                return w.prefix(1).uppercased() + w.dropFirst()
            }
        }
        return nil
    }

    private static func gregorian(_ tz: TimeZone) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = tz; return c }
}
