import SwiftUI

/// Settings > Remote state that outlives the view: the last Test connection outcome and the fetched model list.
/// The harness reads it (`state.ui.remote`) so on-device checks see what the screen shows.
@MainActor
final class RemoteSettingsModel: ObservableObject {
    static let shared = RemoteSettingsModel()
    @Published private(set) var testing = false
    @Published private(set) var result: RemoteTestResult?
    @Published private(set) var models: [RemoteModelInfo] = []
    @Published private(set) var fetchError: String?
    @Published private(set) var fetching = false
    private var testToken = 0

    func setModelsForTests(_ m: [RemoteModelInfo]) { models = m }

    /// Row text for the result: latency / model count / error.
    var resultLine: String? {
        guard let r = result else { return nil }
        if r.ok {
            var s = "Connected in \(r.latencyMs) ms, \(r.modelCount) model\(r.modelCount == 1 ? "" : "s")"
            if r.modelListed == false { s += " (the model name is not in the list)" }
            return s
        }
        return "Failed after \(r.latencyMs) ms: \(r.error ?? "unknown error")"
    }

    /// Test connection against the stored remote config; the key error and config problems are reported, never sent past.
    func test(store: SettingsStore = .shared) async {
        testToken += 1
        let token = testToken
        testing = true
        result = nil
        let r = await RemoteDiagnostics.testConnection(config: store.llm.remote)
        guard token == testToken else { return }
        result = r
        if r.ok { models = r.models }
        RemoteWindowLookup.forget()   // a server that was silent may report its window now
        testing = false
    }

    func fetchModels(store: SettingsStore = .shared) async {
        fetching = true
        fetchError = nil
        defer { fetching = false }
        do {
            models = try await RemoteDiagnostics.listModels(config: store.llm.remote)
            VLog.logger("remote.test").info("[remote.test] fetch models count=\(self.models.count)")
        } catch {
            fetchError = RemoteOpenAIProvider.mapError(error).localizedDescription
            VLog.logger("remote.test").info("[remote.test] fetch models failed \(self.fetchError ?? "")")
        }
    }

    var json: [String: Any] {
        var o: [String: Any] = ["testing": testing, "models": models.map(\.id), "fetching": fetching]
        o["resultLine"] = resultLine ?? NSNull()
        o["ok"] = result?.ok ?? NSNull()
        o["latencyMs"] = result?.latencyMs ?? NSNull()
        o["modelCount"] = result?.modelCount ?? NSNull()
        o["error"] = result?.error ?? NSNull()
        o["fetchError"] = fetchError ?? NSNull()
        return o
    }
}

/// S04: the Remote tab. Base URL, model name + fetched-model picker, API key (Keychain), timeout, server type,
/// Test connection with a result row, and the route status chip while fallback is active.
struct RemoteSettingsView: View {
    @ObservedObject private var store: SettingsStore
    @ObservedObject private var model: RemoteSettingsModel
    @ObservedObject private var route = RouteStatus.shared

    init(store: SettingsStore = .shared, model: RemoteSettingsModel = .shared) {
        self.store = store
        self.model = model
    }

    private var baseURL: Binding<String> { Binding(get: { store.llm.remote.baseURL }, set: { store.llm.remote.baseURL = $0 }) }
    private var modelName: Binding<String> { Binding(get: { store.llm.remote.modelName }, set: { store.llm.remote.modelName = $0 }) }
    /// Tokens of the endpoint's window, "" = automatic. Used when the server does not report one.
    private var contextWindow: Binding<String> {
        Binding(get: { store.llm.remote.contextWindow > 0 ? String(store.llm.remote.contextWindow) : "" },
                set: { store.llm.remote.contextWindow = max(0, Int($0.trimmingCharacters(in: .whitespaces)) ?? 0) })
    }
    private var apiKey: Binding<String> { Binding(get: { store.llm.remote.apiKey }, set: { store.llm.remote.apiKey = $0 }) }

    var body: some View {
        Form {
            if route.kind != .ok { chipSection }
            Section("Server") {
                TextField("http://100.119.72.125:8080/v1", text: baseURL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .harnessControl(id: "remote.baseURL", text: baseURL)
                if let problem = store.remoteConfigProblem {
                    Text(problem).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("remote.configProblem")
                }
                Button { cycleServerType() } label: {
                    HStack { Text("Server type"); Spacer(); Text(store.llm.remote.serverType.rawValue).foregroundStyle(.secondary) }
                }
                .harnessControl(id: "remote.serverType") { cycleServerType() }
            }
            Section("Model") {
                TextField("Model name", text: modelName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .harnessControl(id: "remote.modelName", text: modelName)
                Button { Task { await model.fetchModels(store: store) } } label: {
                    HStack { Text("Fetch models"); if model.fetching { Spacer(); ProgressView() } }
                }
                .disabled(model.fetching)
                .harnessControl(id: "remote.fetchModels") { Task { await model.fetchModels(store: store) } }
                if let e = model.fetchError {
                    Text(e).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("remote.fetchError")
                }
                ForEach(Array(model.models.enumerated()), id: \.offset) { i, m in
                    Button { store.llm.remote.modelName = m.id } label: {
                        HStack {
                            Image(systemName: m.id == store.llm.remote.modelName ? "checkmark.circle.fill" : "circle")
                            Text(m.id).lineLimit(1)
                            if let n = m.nCtx { Spacer(); Text("ctx \(n)").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .harnessControl(id: "remote.model.\(i)") { store.llm.remote.modelName = m.id }
                }
            }
            Section("API key") {
                SecureField("API key (optional)", text: apiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .harnessControl(id: "remote.apiKey", text: apiKey)
                Text("Stored in the Keychain, never in settings.json.").font(.footnote).foregroundStyle(.secondary)
                if let e = store.keychainReadError {
                    Text("The saved API key could not be read. (\(e))")
                        .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("remote.keychainError")
                }
            }
            Section("Timeout") {
                HStack {
                    Text("First-token timeout")
                    Spacer()
                    Button { bumpTimeout(-0.5) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .harnessControl(id: "remote.timeout.dec") { bumpTimeout(-0.5) }
                    Text(String(format: "%.1f s", store.llm.remote.timeoutSeconds)).monospacedDigit()
                        .accessibilityIdentifier("remote.timeout.value")
                    Button { bumpTimeout(0.5) } label: { Image(systemName: "plus.circle") }
                        .buttonStyle(.borderless)
                        .harnessControl(id: "remote.timeout.inc") { bumpTimeout(0.5) }
                }
            }
            Section("Context window") {
                TextField("automatic", text: contextWindow)
                    .keyboardType(.numberPad)
                    .harnessControl(id: "remote.contextWindow", text: contextWindow)
                Text("The window of this server's model in tokens. The server's own report wins; with neither, the phone model's context size is used.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Connection") {
                Button { Task { await model.test(store: store) } } label: {
                    HStack { Text("Test connection"); if model.testing { Spacer(); ProgressView() } }
                }
                .disabled(model.testing)
                .harnessControl(id: "remote.test") { Task { await model.test(store: store) } }
                if let line = model.resultLine, let ok = model.result?.ok {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(ok ? Color.green : Color.red)
                        Text(line).font(.callout)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("remote.result")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private var chipSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                Text(route.chipLabel(mode: store.llm.mode)).fontWeight(.semibold)
                if !route.detail.isEmpty { Text(route.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
            }
            .foregroundStyle(route.kind == .unavailable ? Color.red : Color.orange)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("remote.chip")
        }
    }

    private func cycleServerType() {
        let all = RemoteServerType.allCases
        let i = all.firstIndex(of: store.llm.remote.serverType) ?? 0
        store.llm.remote.serverType = all[(i + 1) % all.count]
    }

    private func bumpTimeout(_ d: TimeInterval) {
        store.llm.remote.timeoutSeconds = min(30, max(0.5, store.llm.remote.timeoutSeconds + d))
    }
}
