import SwiftUI

/// S03: persona editor. Name, prompt (live token count against the HARD 25%-of-n_ctx limit measured with the
/// loaded tokenizer), default model, sampling overrides, the read-only always-appended mood instruction, and
/// Reset for a built-in. Save is refused by the store when the prompt is over the limit; the message is shown.
struct PersonaEditorView: View {
    let personaID: UUID
    @ObservedObject private var store: PersonaStore
    @ObservedObject private var sheet = PersonaSheetState.shared
    @State private var name = ""
    @State private var prompt = ""
    @State private var model = ""
    @State private var temperature = ""
    @State private var topP = ""
    @State private var tokens = 0
    @State private var loaded = false
    @State private var errorText: String?
    private var error: String? {
        get { errorText }
        nonmutating set { errorText = newValue; sheet.saveError = newValue }
    }
    @State private var saved = false

    init(personaID: UUID, store: PersonaStore = .shared) {
        self.personaID = personaID
        self.store = store
    }

    /// Catalog models by file name, plus the persona's current choice when it is not in the catalog (a custom GGUF).
    private var modelChoices: [(file: String, label: String)] {
        var out = ModelCatalog.bundled.entries.map { (file: $0.hfFilename, label: $0.displayName) }
        if !model.isEmpty, !out.contains(where: { $0.file == model }) { out.append((file: model, label: model)) }
        return out
    }

    private var persona: Persona? { store.persona(id: personaID) }
    private var over: Bool { tokens > store.tokenLimit }

    var body: some View {
        Form {
            if let error {
                Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("persona.saveError") }
            }
            Section {
                Button("Save") { save() }.harnessControl(id: "persona.save") { save() }
                if persona?.isBuiltIn == true {
                    Button("Reset to default") { reset() }.harnessControl(id: "persona.reset") { reset() }
                } else {
                    Button("Delete", role: .destructive) { delete() }.harnessControl(id: "persona.delete") { delete() }
                }
            }
            Section("Name") {
                TextField("Name", text: $name).harnessControl(id: "persona.name", text: $name)
            }
            // Every control sits above the tall prompt editor: the Form is a lazy List, and inside the Settings drawer
            // (header + tab strip) rows below the prompt are beyond the viewport and would never be instantiated.
            Section("Default model (optional)") {
                Picker("Model", selection: $model) {
                    Text("Keep the active model").tag("")
                    ForEach(modelChoices, id: \.file) { Text($0.label).tag($0.file) }
                }
                .pickerStyle(.menu)
                .harnessControl(id: "persona.model", text: $model)
            }
            Section("Sampling overrides (blank = model default)") {
                TextField("temperature", text: $temperature).keyboardType(.decimalPad)
                    .harnessControl(id: "persona.temperature", text: $temperature)
                TextField("topP", text: $topP).keyboardType(.decimalPad)
                    .harnessControl(id: "persona.topP", text: $topP)
            }
            Section {
                TextEditor(text: $prompt)
                    .frame(minHeight: 160)
                    .harnessControl(id: "persona.prompt", text: $prompt)
                Text("\(tokens) / \(store.tokenLimit) tokens (25% of n_ctx \(store.contextTokens))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(over ? Color.red : Color.secondary)
                    .accessibilityIdentifier("persona.tokens")
            } header: { Text("Prompt") }
            Section {
                Text(MoodPrompt.instruction()).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("persona.moodPreview")
            } header: { Text("Always appended last (read-only)") }
              footer: { Text("The mood instruction keeps the face working; it cannot be removed or edited.") }
        }
        .navigationTitle(persona?.name ?? "Persona")
        .task { load() }
        .task(id: prompt) { tokens = await store.countTokens(PromptComposer.sanitizePersona(prompt)) }
        .overlay(alignment: .bottom) {
            if saved { Text("Saved").padding(8).background(.thinMaterial, in: Capsule()).accessibilityIdentifier("persona.savedToast") }
        }
    }

    private func load() {
        guard !loaded, let p = persona else { return }
        loaded = true
        name = p.name; prompt = p.systemPrompt; model = p.defaultModelID ?? ""
        let v = p.samplingOverrides?.values ?? [:]
        temperature = v["temperature"].map { "\($0)" } ?? ""
        topP = v["topP"].map { "\($0)" } ?? ""
    }

    private func overrides() throws -> SamplingOverrides? {
        var v: [String: Double] = [:]
        for (k, s) in [("temperature", temperature), ("topP", topP)] {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            guard let d = Double(t) else { throw PersonaError.invalidOverrides("\(k) is not a number") }
            v[k] = d
        }
        return v.isEmpty ? nil : try SamplingOverrides(json: v.mapValues { $0 as Any })
    }

    private func save() {
        Task {
            do {
                let o = try overrides()
                _ = try await store.update(id: personaID, name: name, prompt: prompt,
                                           defaultModelID: .some(model), samplingOverrides: .some(o))
                error = nil
                saved = true
                sheet.lastSaved = name
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                saved = false
            } catch let e as PersonaError {
                error = e.description
            } catch { self.error = "\(error)" }
        }
    }

    private func reset() {
        Task {
            do {
                let p = try await store.resetBuiltIn(id: personaID)
                name = p.name; prompt = p.systemPrompt; model = ""; temperature = ""; topP = ""; error = nil
            } catch { self.error = "\(error)" }
        }
    }

    private func delete() {
        Task {
            do { try await store.delete(id: personaID); sheet.editing = nil } catch { self.error = "\(error)" }
        }
    }
}
