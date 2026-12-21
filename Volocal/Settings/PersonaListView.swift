import SwiftUI

/// Presentation state of the persona sheet (opened from the chat toolbar and by the harness `open_persona`).
/// S01 later hosts these views in its Persona tab; the views themselves do not change.
@MainActor
final class PersonaSheetState: ObservableObject {
    static let shared = PersonaSheetState()
    @Published var isPresented = false
    /// Persona being edited (editor pushed on the list's stack), nil = the list.
    @Published var editing: UUID?
    /// Last save/reset/delete error shown by the editor (`persona.saveError`), nil when none (harness `state.personaUI`).
    @Published var saveError: String?
    @Published var lastSaved: String?
}

/// S03: the saved personas with the active check, select / duplicate / edit / create / delete.
struct PersonaListView: View {
    @ObservedObject private var store: PersonaStore
    @ObservedObject private var sheet = PersonaSheetState.shared
    @State private var message: String?
    /// Hosted inside the settings drawer's Persona tab: the drawer owns Done.
    private let embedded: Bool
    @State private var showModels = false

    init(store: PersonaStore = .shared, embedded: Bool = false) { self.store = store; self.embedded = embedded }

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.personas) { p in
                    HStack(spacing: 10) {
                        Image(systemName: p.id == store.activePersona.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(p.id == store.activePersona.id ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.headline)
                            Text(p.systemPrompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Button { run { _ = try await store.select(id: p.id) } } label: { Image(systemName: "checkmark") }
                            .buttonStyle(.borderless)
                            .harnessControl(id: "persona.select.\(p.id.uuidString)") { run { _ = try await store.select(id: p.id) } }
                        Button { run { _ = try await store.duplicate(id: p.id) } } label: { Image(systemName: "plus.square.on.square") }
                            .buttonStyle(.borderless)
                            .harnessControl(id: "persona.duplicate.\(p.id.uuidString)") { run { _ = try await store.duplicate(id: p.id) } }
                        Button { sheet.editing = p.id } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                            .harnessControl(id: "persona.edit.\(p.id.uuidString)") { sheet.editing = p.id }
                    }
                }
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("persona.message")
                }
                Button { showModels = true } label: { Label("Local models", systemImage: "internaldrive") }
                    .harnessControl(id: "persona.models") { showModels = true }
            }
            .navigationTitle("Personas")
            .navigationDestination(isPresented: $showModels) { ImportModelView() }
            .navigationDestination(item: $sheet.editing) { id in PersonaEditorView(personaID: id, store: store) }
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { sheet.isPresented = false }
                            .harnessControl(id: "persona.done") { sheet.isPresented = false }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { run { let p = try await store.create(name: uniqueName(), prompt: "You are a helpful companion."); sheet.editing = p.id } } label: { Image(systemName: "plus") }
                        .harnessControl(id: "persona.new") { run { let p = try await store.create(name: uniqueName(), prompt: "You are a helpful companion."); sheet.editing = p.id } }
                }
            }
        }
    }

    private func uniqueName() -> String {
        var n = 1
        while store.persona(named: "New persona \(n)") != nil { n += 1 }
        return "New persona \(n)"
    }

    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            do { try await op(); message = nil } catch { message = "\(error)" }
        }
    }
}

