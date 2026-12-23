import Foundation

/// The time limits tools declare (spec 4I). A tool has no limit unless its definition declares one for a real reason; a declared limit
/// can be changed by the user in Settings (next to the tool), is persisted, and can be reset to the tool's own value.
@MainActor
final class ToolLimits: ObservableObject {
    static let shared = ToolLimits()
    static let range: ClosedRange<Double> = 1...600
    private static let key = "toolLimits.v1"

    /// Limits tools declare, by tool name (tools without one are absent).
    @Published private(set) var declared: [String: TimeInterval] = [:]
    @Published private(set) var overrides: [String: Double]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        overrides = (defaults.dictionary(forKey: Self.key) as? [String: Double]) ?? [:]
    }

    func declare(_ name: String, _ limit: TimeInterval?) {
        if let limit { declared[name] = limit } else { declared.removeValue(forKey: name) }
    }

    /// The tools that declare a limit, in name order.
    var names: [String] { declared.keys.sorted() }

    /// The limit in force for `tool`: the user's, else the tool's own; nil when the tool declares none.
    func limit(for tool: any Tool) -> TimeInterval? {
        guard let own = tool.timeout else { return nil }
        return overrides[tool.name] ?? own
    }
    func seconds(for name: String) -> TimeInterval? { declared[name].map { overrides[name] ?? $0 } }
    func isChanged(_ name: String) -> Bool { overrides[name] != nil }

    func set(_ name: String, seconds: Double) {
        guard declared[name] != nil else { return }
        overrides[name] = min(max(seconds, Self.range.lowerBound), Self.range.upperBound)
        defaults.set(overrides, forKey: Self.key)
    }
    func reset(_ name: String) {
        overrides.removeValue(forKey: name)
        defaults.set(overrides, forKey: Self.key)
    }
}
