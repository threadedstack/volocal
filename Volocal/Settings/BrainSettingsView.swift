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
            BrainSection("Context window", anchor: "context") {
                HStack(spacing: 8) {
                    ForEach(ContextInitParams.nCtxSteps, id: \.self) { n in
                        let on = model.nCtx == n
                        Button { Task { await model.setNCtx(n) } } label: {
                            VStack(spacing: 2) {
                                Text("\(n)").font(.subheadline.weight(on ? .bold : .regular))
                                if let f = nCtxFit(n) { Text(f.label).font(.caption2).foregroundStyle(f.color) }
                            }
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .background(on ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.activating != nil)
                        .harnessControl(id: "brain.nctx.\(n)") { Task { await model.setNCtx(n) } }
                    }
                }
                Text("A bigger window remembers more of the conversation and uses more memory. The model reloads when you change it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            SamplingSettingsView(model: model)
            TemplatePickerView(model: model)
        }
    }

    private func nCtxFit(_ n: Int) -> BrainFit? {
        if let r = model.activeRecord { return model.fit(r, nCtx: n) }
        if let e = model.catalog.entry(filename: model.activeFileName) { return model.fit(e, nCtx: n) }
        return nil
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
