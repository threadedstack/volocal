import SwiftUI

/// S02: the Brain tab. LLM mode, the active model with the model manager and Hugging Face search as inline pages,
/// the context window (n_ctx) with live fit badges, sampling, and the chat template with thinking toggle.
struct BrainSettingsView: View {
    @ObservedObject private var model: BrainSettingsModel
    @ObservedObject private var settings: SettingsStore

    init(model: BrainSettingsModel = .shared) {
        self.model = model
        self.settings = model.settings
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.page != .main { backBar }
            if let m = model.message { banner(m) }
            switch model.page {
            case .main: mainForm
            case .models: ModelListView(model: model)
            case .hf: HFSearchView(model: model)
            }
        }
    }

    private var backBar: some View {
        HStack {
            Button {
                model.page = model.page == .hf ? .models : .main
            } label: { Label(model.page == .hf ? "Models" : "Brain", systemImage: "chevron.left") }
                .harnessControl(id: "brain.back") { model.page = model.page == .hf ? .models : .main }
            Spacer()
            Text(model.page == .hf ? "Hugging Face" : "Models").font(.headline)
            Spacer()
            Color.clear.frame(width: 60, height: 1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func banner(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(model.messageIsError ? Color.red : Color.green)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 6)
            .accessibilityIdentifier("brain.message")
    }

    private var mainForm: some View {
        BrainScroll(jump: $model.scrollTarget) {
            BrainSection("LLM mode", anchor: "mode") {
                ForEach(LLMMode.allCases, id: \.self) { m in
                    let on = settings.llm.mode == m
                    Button { model.setMode(m) } label: {
                        HStack {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.green : Color.secondary)
                            Text(BrainSettingsModel.modeTitle(m))
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                    .harnessControl(id: "brain.mode.\(BrainSettingsModel.modeID(m))") { model.setMode(m) }
                }
                Text(settings.llm.mode == .localOnly
                     ? "Everything runs on this phone."
                     : "The remote server is set up on the Remote tab; the phone answers when it cannot.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            BrainSection("Model", anchor: "model") {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(model.activeTitle).font(.headline)
                        Spacer()
                        if let f = model.activeFit { FitBadge(fit: f) }
                    }
                    Text(model.activating != nil ? "loading \(model.activating ?? "")" : model.loadStateLabel)
                        .font(.caption).foregroundStyle(.secondary)
                    if let f = model.activeFit {
                        Text("About \(Int(f.needMB)) MB of memory at \(model.nCtx) tokens of context")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("brain.activeModel")
                Button { model.page = .models } label: {
                    HStack { Label("Manage models", systemImage: "internaldrive"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                }
                .buttonStyle(.plain)
                .harnessControl(id: "brain.models.open") { model.page = .models }
            }
            BrainSection("Context size", anchor: "context") {
                ContextSizeControls(model: model)
            }
            BrainSection("Auto-compact", anchor: "autocompact") {
                Toggle("Auto-compact", isOn: Binding(get: { model.autoCompact }, set: { model.setAutoCompact($0) }))
                    .harnessControl(id: "brain.autocompact") { model.setAutoCompact(!model.autoCompact) }
                Text("On: the prompt carries notes of the older conversation and the window moves in steps. Off: no notes in the prompt; the oldest exchanges simply leave the window. Notes are still saved.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            SamplingSettingsView(model: model)
            TemplatePickerView(model: model)
        }
    }
}

/// The active model's context size: the automatic value (min of the trained length and what fits in memory) unless the user types
/// their own, up to the trained length. A value past what fits only gets a warning. Stored per model, applied when the model loads.
private struct ContextSizeControls: View {
    @ObservedObject var model: BrainSettingsModel
    @State private var draft = ""

    private var user: Int { model.userNCtx }
    private var value: Int? { Int(draft.trimmingCharacters(in: .whitespaces)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(user == 0 ? "Automatic: \(model.autoNCtx) tokens" : "Custom: \(user) tokens (automatic would be \(model.autoNCtx))")
                .font(.subheadline.weight(.semibold))
            if model.trainedNCtx > 0 {
                Text("This model was trained for up to \(model.trainedNCtx) tokens.").font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                TextField("tokens", text: $draft)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .harnessControl(id: "brain.nctx.value", text: $draft)
                Button("Set") { apply() }
                    .buttonStyle(.bordered)
                    .disabled(model.activating != nil || value == nil)
                    .harnessControl(id: "brain.nctx.apply") { apply() }
                Button("Reset to automatic") { Task { draft = ""; await model.setNCtx(0) } }
                    .buttonStyle(.bordered)
                    .disabled(model.activating != nil || user == 0)
                    .harnessControl(id: "brain.nctx.reset") { Task { draft = ""; await model.setNCtx(0) } }
            }
            if let n = value, let w = model.contextWarning(n) {
                Text(w).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("brain.nctx.warning")
            }
            Text("A longer context remembers more of the conversation and uses more memory. The model reloads when you change it.")
                .font(.footnote).foregroundStyle(.secondary)
            Text(model.budgetLine)
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityIdentifier("brain.budget")
                .task(id: model.tick) { await model.refreshBudget() }
        }
    }

    private func apply() {
        guard let n = value else { return }
        Task { await model.setNCtx(n) }
    }
}

/// The fits / tight / won't fit chip next to a model.
struct FitBadge: View {
    let fit: BrainFit

    var body: some View {
        Text(fit.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(fit.color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(fit.color.opacity(0.18), in: Capsule())
            .accessibilityLabel("memory fit \(fit.label)")
    }
}

/// A titled group of rows on the Brain pages: a plain card in a scroll view. Not a `Form`/`List`: those build rows lazily, and
/// every control here must exist on screen so the harness (and VoiceOver) can reach it.
struct BrainSection<Content: View>: View {
    let title: String?
    let anchor: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, anchor: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.anchor = anchor
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title.uppercased()).font(.caption).foregroundStyle(.white.opacity(0.55)).padding(.leading, 6)
            }
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
        }
        .id(anchor ?? title ?? "")
    }
}

struct BrainScroll<Content: View>: View {
    var jump: Binding<String?> = .constant(nil)
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) { content }
                    .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: jump.wrappedValue) { _, to in
                guard let to else { return }
                withAnimation { proxy.scrollTo(to, anchor: .top) }
                jump.wrappedValue = nil
            }
        }
    }
}
