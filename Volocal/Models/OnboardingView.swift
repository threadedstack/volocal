import SwiftUI

/// Harness `onboarding_scroll`: scrolls the onboarding content to an anchor (`download`).
@MainActor
final class OnboardingScroll: ObservableObject {
    static let shared = OnboardingScroll()
    @Published var target: String?
}

/// Onboarding screen showing all model download status with per-model progress. The content scrolls when the
/// screen is too short for it (landscape); when it fits it is spread over the height as before.
struct OnboardingView: View {
    @EnvironmentObject var modelManager: UnifiedModelManager
    @ObservedObject private var scroll = OnboardingScroll.shared
    @ObservedObject private var settings: SettingsStore
    @ObservedObject private var packs: KnowledgePacks
    @State private var isDownloading = false
    /// Decided once, when the screen first appears: no required model on the phone yet. It stays for the whole first launch, while models arrive.
    @State private var offerGeneral: Bool?

    init(settings: SettingsStore = .shared, packs: KnowledgePacks = .shared) {
        self.settings = settings
        self.packs = packs
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollViewReader { proxy in
                    ScrollView {
                        content
                            .frame(maxWidth: .infinity, minHeight: geo.size.height)
                            .harnessFrame("onboarding.content")
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .harnessFrame("onboarding.viewport")
                    .onChange(of: scroll.target) { _, to in
                        guard let to else { return }
                        proxy.scrollTo(to, anchor: .bottom)
                        scroll.target = nil
                    }
                }
            }
            .navigationTitle("")
            .onAppear {
                if offerGeneral == nil { offerGeneral = !ModelRegistry.ModelType.allCases.contains { modelManager.modelStates[$0]?.isReady == true } }
            }
        }
    }

    private var content: some View {
        VStack(spacing: 32) {
            Spacer()

            // App icon area
            VStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 80))
                    .foregroundStyle(.blue)

                Text("Volocal")
                    .font(.largeTitle.bold())

                Text("On-device voice AI")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            // Model status cards
            VStack(spacing: 12) {
                ForEach(ModelRegistry.ModelType.allCases) { type in
                    ModelStatusCard(
                        type: type,
                        state: modelManager.modelStates[type] ?? .notDownloaded,
                        onRetry: {
                            Task { await modelManager.retryModel(type) }
                        }
                    )
                }
            }
            .padding(.horizontal)

            // First launch only: an app that already had its models finds General in Settings.
            if offerGeneral == true {
                KnowledgeOfferRow(settings: settings, packs: packs)
                    .padding(.horizontal)
            }

            // Wi-Fi recommendation
            Text("Recommended: download over Wi-Fi (~2.3 GB total)")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            // Download button
            Button {
                isDownloading = true
                Task {
                    await modelManager.downloadAllModels()
                    isDownloading = false
                }
            } label: {
                HStack {
                    if isDownloading {
                        ProgressView()
                            .tint(.white)
                            .padding(.trailing, 4)
                    }
                    Text(isDownloading ? "Downloading..." : "Download All Models")
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isDownloading || modelManager.allModelsReady)
            .harnessControl(id: "onboarding.download") {
                guard !isDownloading, !modelManager.allModelsReady else { return }
                isDownloading = true
                Task {
                    await modelManager.downloadAllModels()
                    isDownloading = false
                }
            }
            .padding(.horizontal)
            .harnessFrame("onboarding.download")
            .id("download")

            if let notice = modelManager.missingNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
                    .accessibilityIdentifier("onboarding.missing")
            }

            if let error = modelManager.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }

            Spacer().frame(height: 20)
        }
    }
}

// MARK: - Offline knowledge offer

/// The first-launch row for the General knowledge pack (section 4 of the knowledge plan): its sizes and a switch that starts on. The pack downloads in
/// the background once the required models are on the phone; it never holds up the first conversation.
struct KnowledgeOfferRow: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var packs: KnowledgePacks
    private var general: CatalogPack? { packs.catalog.first { $0.id == KnowledgePacks.generalID } }

    private var isOn: Binding<Bool> {
        Binding(get: { settings.knowledgeOffer == .on }, set: { settings.knowledgeOffer = $0 ? .on : .off })
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "books.vertical")
                .font(.title3)
                .frame(width: 32)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Offline knowledge: General")
                    .font(.body.weight(.medium))
                if let g = general {
                    Text("\(KnowledgePacks.sizeText(g.downloadBytes)) download · \(KnowledgePacks.sizeText(g.installedBytes)) on this iPhone")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("onboarding.knowledge.sizes")
                }
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .harnessControl(id: "onboarding.knowledge") { isOn.wrappedValue.toggle() }
        }
        .padding()
        .background(Color(.systemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .onAppear { if settings.knowledgeOffer == .notShown { settings.knowledgeOffer = .on } }
        .task { await packs.refreshCatalog() }
    }
}

// MARK: - Model Status Card

struct ModelStatusCard: View {
    let type: ModelRegistry.ModelType
    let state: UnifiedModelManager.ModelState
    var onRetry: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: type.icon)
                .font(.title3)
                .frame(width: 32)
                .foregroundStyle(state.isReady ? .green : .secondary)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(type.displayName)
                        .font(.body.weight(.medium))
                    Spacer()
                    statusLabel
                }

                if case .downloading(let progress) = state {
                    ProgressView(value: progress)
                        .tint(.blue)
                }
            }

            if state.isReady {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if case .error = state {
                Button {
                    onRetry?()
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundStyle(.orange)
                }
                .harnessControl(id: "onboarding.retry.\(type.rawValue)") { onRetry?() }
            }
        }
        .padding()
        .background(Color(.systemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch state {
        case .notDownloaded:
            Text(type.sizeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)
        case .downloading(let progress):
            Text("\(Int(progress * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.blue)
        case .downloaded:
            Text("Ready")
                .font(.caption)
                .foregroundStyle(.green)
        case .error(let msg):
            Text(msg)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }
}
