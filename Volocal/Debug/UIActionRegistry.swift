import SwiftUI

/// Single UI-driving mechanism for the harness. Every interactive control is declared with
/// `.harnessControl(id:action:)` (or `.harnessControl(id:text:)` for text fields): it sets the
/// accessibility identifier (visible to XCUITest) and, in DEBUG, registers the same action
/// closure the real tap runs so `ui_action{id}` / `ui_set_text{id,text}` drive the real code.
/// In release builds only the accessibility identifier remains.
extension View {
    func harnessControl(id: String, action: @escaping () -> Void) -> some View {
        modifier(HarnessControlModifier(id: id, kind: .action(action)))
    }

    func harnessControl(id: String, text: Binding<String>) -> some View {
        modifier(HarnessControlModifier(id: id, kind: .text(text)))
    }
}

struct HarnessControlModifier: ViewModifier {
    enum Kind {
        case action(() -> Void)
        case text(Binding<String>)
    }

    let id: String
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content
            .accessibilityIdentifier(id)
            #if DEBUG
            .onAppear { register() }
            .onChange(of: isEnabled) { _, _ in register() }
            .onDisappear { UIActionRegistry.shared.unregister(id: id) }
            #endif
    }

    #if DEBUG
    private func register() {
        switch kind {
        case .action(let action): UIActionRegistry.shared.register(id: id, kind: "action", enabled: isEnabled, action: action)
        case .text(let binding): UIActionRegistry.shared.register(id: id, enabled: isEnabled, text: binding)
        }
    }
    #endif
}

#if DEBUG
/// Registry of live harness-controllable controls. Entries exist only while the control is on
/// screen (registered on appear, removed on disappear).
@MainActor
final class UIActionRegistry {
    static let shared = UIActionRegistry()

    struct Entry {
        let kind: String            // "action" | "text"
        let action: (() -> Void)?
        let text: Binding<String>?
        var enabled = true
    }

    private(set) var entries: [String: Entry] = [:]
    private(set) var invocations: [String: Int] = [:]

    func register(id: String, kind: String, enabled: Bool = true, action: @escaping () -> Void) {
        entries[id] = Entry(kind: kind, action: action, text: nil, enabled: enabled)
    }

    func register(id: String, enabled: Bool = true, text: Binding<String>) {
        entries[id] = Entry(kind: "text", action: nil, text: text, enabled: enabled)
    }

    func unregister(id: String) { entries[id] = nil }

    func perform(id: String) throws {
        guard let entry = entries[id] else {
            throw HarnessError("no control '\(id)' on screen. registered: \(entries.keys.sorted().joined(separator: ","))")
        }
        guard entry.enabled else { throw HarnessError("control '\(id)' is disabled") }
        guard let action = entry.action else { throw HarnessError("control '\(id)' is a text field; use ui_set_text") }
        invocations[id, default: 0] += 1
        action()
    }

    func setText(id: String, text: String) throws {
        guard let entry = entries[id] else {
            throw HarnessError("no control '\(id)' on screen. registered: \(entries.keys.sorted().joined(separator: ","))")
        }
        guard entry.enabled else { throw HarnessError("control '\(id)' is disabled") }
        guard let binding = entry.text else { throw HarnessError("control '\(id)' is not a text field") }
        invocations[id, default: 0] += 1
        binding.wrappedValue = text
    }

    func tree() -> [[String: Any]] {
        entries.keys.sorted().map { id -> [String: Any] in
            var o: [String: Any] = ["id": id, "kind": entries[id]!.kind, "enabled": entries[id]!.enabled, "invocations": invocations[id] ?? 0]
            if let t = entries[id]!.text { o["value"] = t.wrappedValue }   // what a text control (or a read-only preview) shows now
            return o
        }
    }
}
#endif
