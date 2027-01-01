import Foundation

/// Whether a sense can read what it reads: `granted`, `denied` (the user said no, or the system restricts it), `unavailable` (this phone cannot).
struct SenseAccess: Equatable, Sendable {
    enum State: String, Sendable { case unknown, granted, denied, unavailable }
    var state: State = .unknown
    var detail = ""
    static let granted = SenseAccess(state: .granted)
    static func denied(_ why: String) -> SenseAccess { .init(state: .denied, detail: why) }
    static func unavailable(_ why: String) -> SenseAccess { .init(state: .unavailable, detail: why) }
    var json: [String: Any] { ["access": state.rawValue, "detail": detail] }
}

/// One sense of the phone in perception mode: it asks for what it needs, then writes its one-line reading whenever the reading changes.
@MainActor
protocol PerceptionSense: AnyObject {
    /// The sense's fixed word (`SituationReport.Sense.name`).
    var word: String { get }
    var access: SenseAccess { get }
    /// Shows the system permission prompt when it has not been answered; returns when it has been (or there is nothing to ask).
    func requestAccess() async
    /// Begins reading; `write` stores a reading (the store drops an unchanged one).
    func start(write: @escaping @MainActor (String) -> Void)
    func stop()
    /// A poll tick for readings the system gives no change notification for.
    func refresh()
}
extension PerceptionSense { func refresh() {} }
