import Foundation

/// What the LLM route is doing right now, for the face's status dot and the drawer chip (spec 4A "subtle status
/// indicator"). The router (R02) sets `kind` on fallback / remote failure and back to `.ok` when remote is healthy;
/// until a route is in flight the chip reflects the configured `LLMMode`.
@MainActor
final class RouteStatus: ObservableObject {
    static let shared = RouteStatus()

    enum Kind: String, Sendable {
        case ok, fallback, unavailable
        /// The remote model is reasoning before its first word (R02 budget is longer).
        case thinking
    }

    @Published private(set) var kind: Kind = .ok
    @Published private(set) var detail = ""

    func set(_ kind: Kind, detail: String = "") {
        guard kind != self.kind || detail != self.detail else { return }
        self.kind = kind
        self.detail = detail
        VLog.logger("ui").info("[ui] route=\(kind.rawValue) detail=\(detail)")
    }

    /// Chip text for the drawer: local / remote / fallback.
    func chipLabel(mode: LLMMode) -> String {
        switch kind {
        case .fallback: return "Fallback: local"
        case .unavailable: return "Remote unavailable"
        case .thinking: return "Remote thinking"
        case .ok: return mode == .localOnly ? "Local" : "Remote"
        }
    }
}
