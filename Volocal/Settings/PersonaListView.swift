import SwiftUI

/// Navigation/error state of the persona screens. They live only in the Settings drawer's Persona tab
/// (`SettingsSheetState`); the harness `open_persona` opens that tab.
@MainActor
final class PersonaSheetState: ObservableObject {
    static let shared = PersonaSheetState()
    /// Persona being edited (editor pushed on the list's stack), nil = the list.
    @Published var editing: UUID?
    /// Last save/reset/delete error shown by the editor (`persona.saveError`), nil when none (harness `state.personaUI`).
    @Published var saveError: String?
    @Published var lastSaved: String?
}

/// S03: the Persona tab: the saved personas with the active check, select / duplicate / edit / create / delete.
struct PersonaListView: View {
    @ObservedObject private var store: PersonaStore
    @ObservedObject private var sheet = PersonaSheetState.shared
    @State private var message: String?

    init(store: PersonaStore = .shared) { self.store = store }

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
                        Button { store.beginSelect(id: p.id); run { _ = try await store.select(id: p.id) } } label: { Image(systemName: "checkmark") }
                            .buttonStyle(.borderless)
                            .harnessControl(id: "persona.select.\(p.id.uuidString)") { store.beginSelect(id: p.id); run { _ = try await store.select(id: p.id) } }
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
                Button { openModels() } label: { Label("Local models", systemImage: "internaldrive") }
                    .harnessControl(id: "persona.models") { openModels() }
            }
            .navigationTitle("Personas")
            .navigationDestination(item: $sheet.editing) { id in PersonaEditorView(personaID: id, store: store) }
            .toolbar {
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

    /// The model manager lives on the Brain tab.
    private func openModels() {
        BrainSettingsModel.shared.page = .models
        SettingsSheetState.shared.tab = .brain
    }

    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            do { try await op(); message = nil } catch { message = "\(error)" }
        }
    }
}

