import SwiftUI

/// Navigation state of the rules screens, which live in the Settings drawer's Rules tab (the harness `rules_state` reads it).
@MainActor
final class RuleSheetState: ObservableObject {
    static let shared = RuleSheetState()
    enum Route: Hashable { case new, edit(UUID) }
    /// The editor pushed on the list's stack; nil = the list.
    @Published var route: Route?
    /// Last save or delete error shown by the editor, nil when none.
    @Published var saveError: String?
}

/// The Rules tab: the user's rules in the order they are injected, each with an on/off switch, move up and down, and edit; a plus adds one.
struct RuleListView: View {
    @ObservedObject private var store: RuleStore
    @ObservedObject private var sheet = RuleSheetState.shared
    @State private var message: String?

    init(store: RuleStore = .shared) { self.store = store }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.rules) { r in
                        HStack(spacing: 10) {
                            Toggle("On", isOn: Binding(get: { r.enabled }, set: { set(r.id, $0) }))
                                .labelsHidden()
                                .harnessControl(id: "rule.toggle.\(r.id.uuidString)") { set(r.id, !r.enabled) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.text).font(.subheadline).lineLimit(3)
                                    .foregroundStyle(r.enabled ? Color.primary : Color.secondary)
                                if r.memory {
                                    Text("For memory notes").font(.caption).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("rule.memory.\(r.id.uuidString)")
                                }
                                if let topic = r.topic {
                                    Text("Topic: \(topic)").font(.caption).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("rule.topic.\(r.id.uuidString)")
                                }
                                if r.enabled, !store.isInUse(r.id) {
                                    Text("Not in use: it does not fit the window.").font(.caption).foregroundStyle(.orange)
                                        .accessibilityIdentifier("rule.notInUse.\(r.id.uuidString)")
                                }
                            }
                            Spacer(minLength: 4)
                            Button { move(r.id, -1) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless)
                                .harnessControl(id: "rule.up.\(r.id.uuidString)") { move(r.id, -1) }
                            Button { move(r.id, 1) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.borderless)
                                .harnessControl(id: "rule.down.\(r.id.uuidString)") { move(r.id, 1) }
                            Button { sheet.route = .edit(r.id) } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless)
                                .harnessControl(id: "rule.edit.\(r.id.uuidString)") { sheet.route = .edit(r.id) }
                        }
                    }
                } footer: {
                    Text(store.rules.isEmpty ? "No rules yet. A rule is text the model follows in every reply, or only when a message is about its topic, or text the note writer follows." : "Rules are added to the prompt in this order, after the persona. A rule with a topic is added only to a message about that topic.")
                }
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("rule.message")
                }
            }
            .task { await store.refreshUse() }
            .navigationTitle("Rules")
            .navigationDestination(item: $sheet.route) { route in
                switch route {
                case .new: RuleEditorView(ruleID: nil, store: store)
                case .edit(let id): RuleEditorView(ruleID: id, store: store)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { sheet.route = .new } label: { Image(systemName: "plus") }
                        .harnessControl(id: "rule.new") { sheet.route = .new }
                }
            }
        }
    }

    private func set(_ id: UUID, _ on: Bool) { run { _ = try store.update(id: id, enabled: on) } }
    private func move(_ id: UUID, _ step: Int) { run { try store.move(id: id, by: step) } }

    private func run(_ op: () throws -> Void) {
        do { try op(); message = nil } catch { message = "\(error)" }
    }
}
