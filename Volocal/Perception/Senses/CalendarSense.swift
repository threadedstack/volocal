import EventKit
import Foundation

private let logger = VLog.logger("perception")

/// `calendar`: what is on now and next today and the next thing after today, and the reminders that are due (EventKit).
@MainActor
final class CalendarSense: PerceptionSense {
    let word = "calendar"
    private(set) var access = SenseAccess()
    private let store = EKEventStore()
    private var write: (@MainActor (String) -> Void)?
    private var observer: NSObjectProtocol?
    private var remindersAllowed = false

    func requestAccess() async {
        var events = false
        do { events = try await store.requestFullAccessToEvents() } catch { logger.error("[perception] calendar access failed: \(error.localizedDescription)") }
        do { remindersAllowed = try await store.requestFullAccessToReminders() } catch { logger.error("[perception] reminders access failed: \(error.localizedDescription)") }
        access = events ? .granted : .denied("calendar access was not given")
    }

    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        guard access.state == .granted else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }
    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil; write = nil
    }

    func refresh() {
        guard write != nil, access.state == .granted else { return }
        let now = Date(), cal = Calendar.current
        let from = cal.startOfDay(for: now), to = cal.date(byAdding: .day, value: 14, to: from) ?? now.addingTimeInterval(14 * 86400)
        let events = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
            .map { SenseWording.CalendarItem(title: $0.title ?? "", start: $0.startDate, end: $0.endDate, allDay: $0.isAllDay) }
        let endOfToday = cal.date(byAdding: .day, value: 1, to: from) ?? to
        let allowed = remindersAllowed
        let tz = TimeZone.current
        Task { @MainActor in
            var reminders: [SenseWording.CalendarItem] = []
            if allowed {
                reminders = await Self.dueReminders(store: store, ending: endOfToday)
            }
            self.write?(SenseWording.calendar(now: Date(), events: events, reminders: reminders, tz: tz))
        }
    }

    private static func dueReminders(store: EKEventStore, ending: Date) async -> [SenseWording.CalendarItem] {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: ending, calendars: nil)
        let found: [(String, Date?, Bool)] = await withCheckedContinuation { c in
            store.fetchReminders(matching: predicate) { rs in
                c.resume(returning: (rs ?? []).map { r in
                    let d = r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                    return (r.title ?? "", d, r.dueDateComponents?.hour == nil)
                })
            }
        }
        return found.compactMap { t, d, noTime in d.map { SenseWording.CalendarItem(title: t, start: $0, end: $0, allDay: noTime) } }
    }
}
