import SwiftUI

/// Strings of the Knowledge tab (kept apart from the view so tests can read them).
enum KnowledgeCopy {
    static let webFooter = "Optional. With a Brave key Volocal looks things up on the web when you are online; the key is kept in the Keychain and sent only to Brave. Without a key, or offline, it answers from the packs on this iPhone."
    static let packsFooter = "A pack is a set of Wikipedia articles kept on this iPhone, so Volocal can look things up with no connection. Downloading needs room for the file and for its copy while it is installed."
    static let licenceName = "CC BY-SA 4.0"
    static let licenceURL = URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!
    static let repoURL = URL(string: "https://github.com/threadedstack/volocal-knowledge")!
    static let credit = "The text of the packs is from Wikipedia, the free encyclopedia, and is licensed under \(licenceName). It was changed: headings and reference sections were removed and the text was split into passages. The packs are shared under the same licence."

    static func articleCount(_ n: Int) -> String { "\(n) \(n == 1 ? "article" : "articles")" }

    /// The line under a pack's title: how many articles, the download and installed sizes, the date of the data.
    static func detail(_ r: KnowledgePacks.Row) -> String {
        "\(articleCount(r.articles)) · \(KnowledgePacks.sizeText(r.downloadBytes)) download · \(KnowledgePacks.sizeText(r.installedBytes)) on this iPhone · data from \(r.dataDate)"
    }

    static func phase(_ p: KnowledgePacks.Phase) -> String {
        func pct(_ f: Double) -> String { "\(Int((f * 100).rounded()))%" }
        switch p {
        case .queued: return "Starting"
        case .downloading(let f): return "Downloading \(pct(f))"
        case .verifying: return "Checking the file"
        case .installing(let f): return "Installing \(pct(f))"
        case .removing: return "Removing"
        case .failed(let why): return why
        }
    }

    /// The data dates of the packs, oldest first, without repeats.
    static func dataDates(_ rows: [KnowledgePacks.Row]) -> String {
        Array(Set(rows.map(\.dataDate))).sorted().joined(separator: ", ")
    }
}

/// The Knowledge tab (section 7 of the knowledge plan): the Brave key, the packs with their filter, and the credits.
struct KnowledgeSettingsView: View {
    @ObservedObject private var packs: KnowledgePacks
    private let keychain: Keychain
    @State private var keyEntry = ""
    @State private var hasKey: Bool
    @State private var keyError: String?

    init(packs: KnowledgePacks = .shared, keychain: Keychain = .app) {
        self.packs = packs
        self.keychain = keychain
        _hasKey = State(initialValue: BraveKey.get(keychain: keychain) != nil)
    }

    private func saveKey() {
        let k = keyEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        do { try BraveKey.set(k, keychain: keychain); keyEntry = ""; hasKey = true; keyError = nil } catch { keyError = "The key could not be saved to the Keychain." }
    }

    private func removeKey() {
        do { try BraveKey.set("", keychain: keychain); hasKey = false; keyError = nil } catch { keyError = "The key could not be removed from the Keychain." }
    }

    var body: some View {
        List {
            webSection
            packsSection
            creditsSection
        }
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .foregroundStyle(.white)
        .task {
            await packs.start()
            await packs.refreshCatalog()
        }
        .accessibilityIdentifier("settings.content.knowledge")
    }

    private var webSection: some View {
        Section {
            if hasKey {
                HStack {
                    Text("Brave key").foregroundStyle(.white)
                    Spacer()
                    Text("••••••••").foregroundStyle(.secondary).accessibilityIdentifier("knowledge.brave.masked")
                }
                Button("Remove key", role: .destructive) { removeKey() }
                    .harnessControl(id: "knowledge.brave.remove") { removeKey() }
            } else {
                SecureField("Brave key", text: $keyEntry)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .harnessControl(id: "knowledge.brave.key", text: $keyEntry)
                Button("Save key") { saveKey() }
                    .disabled(keyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .harnessControl(id: "knowledge.brave.save") { saveKey() }
            }
            if let keyError { Text(keyError).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("knowledge.brave.error") }
        } header: {
            Text("Web search")
        } footer: {
            Text(KnowledgeCopy.webFooter)
        }
        .listRowBackground(Color.white.opacity(0.06))
    }

    private var packsSection: some View {
        Section {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter packs", text: $packs.filter)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .harnessControl(id: "knowledge.filter", text: $packs.filter)
            }
            catalogStatus
            ForEach(packs.visibleRows) { row in
                PackRowView(row: row, packs: packs)
            }
        } header: {
            Text("Packs")
        } footer: {
            Text(KnowledgeCopy.packsFooter)
        }
        .listRowBackground(Color.white.opacity(0.06))
    }

    @ViewBuilder private var catalogStatus: some View {
        switch packs.catalogState {
        case .loading:
            HStack { ProgressView(); Text("Reading the list of packs").foregroundStyle(.secondary) }
        case .failed(let why):
            VStack(alignment: .leading, spacing: 6) {
                Text("The list of packs could not be read, so only the packs on this iPhone are shown. \(why)")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("knowledge.catalog.error")
                Button("Try again") { Task { await packs.refreshCatalog() } }
                    .harnessControl(id: "knowledge.catalog.retry") { Task { await packs.refreshCatalog() } }
            }
        case .idle, .loaded:
            EmptyView()
        }
    }

    private var creditsSection: some View {
        Section {
            Text(KnowledgeCopy.credit).font(.footnote)
            Link(KnowledgeCopy.licenceName, destination: KnowledgeCopy.licenceURL)
                .harnessControl(id: "knowledge.credits.licence") { UIApplication.shared.open(KnowledgeCopy.licenceURL) }
            Link("Packs repository", destination: KnowledgeCopy.repoURL)
                .harnessControl(id: "knowledge.credits.repo") { UIApplication.shared.open(KnowledgeCopy.repoURL) }
            if !packs.rows.isEmpty {
                Text("Data from \(KnowledgeCopy.dataDates(packs.rows))").font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("knowledge.credits.dates")
            }
            ForEach(packs.rows) { row in
                Link("\(row.title): list of articles", destination: KnowledgePacks.articleListURL(row.id))
                    .harnessControl(id: "knowledge.credits.articles.\(row.id)") { UIApplication.shared.open(KnowledgePacks.articleListURL(row.id)) }
            }
        } header: {
            Text("Credits")
        }
        .listRowBackground(Color.white.opacity(0.06))
        .accessibilityIdentifier("knowledge.credits")
    }
}

/// One pack: its title and sizes, and the one control that fits what it is doing (Download, progress with Cancel, or Remove).
private struct PackRowView: View {
    let row: KnowledgePacks.Row
    @ObservedObject var packs: KnowledgePacks

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).font(.body.weight(.medium))
                    Text(KnowledgeCopy.detail(row)).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("knowledge.pack.detail.\(row.id)")
                }
                Spacer(minLength: 8)
                control
            }
            if let phase = row.phase {
                if let f = phase.fraction { ProgressView(value: f) }
                Text(KnowledgeCopy.phase(phase)).font(.caption)
                    .foregroundStyle(phaseIsFailure ? Color.red : Color.secondary)
                    .accessibilityIdentifier("knowledge.pack.status.\(row.id)")
            } else if let why = row.unusable {
                Text("Not usable: \(why)").font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("knowledge.pack.unusable.\(row.id)")
            } else if row.installed {
                Text("Installed").font(.caption).foregroundStyle(.green)
                    .accessibilityIdentifier("knowledge.pack.status.\(row.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("knowledge.pack.\(row.id)")
    }

    private var phaseIsFailure: Bool { if case .failed = row.phase { return true }; return false }

    @ViewBuilder private var control: some View {
        if let phase = row.phase, phase.isBusy {
            if phase == .removing {
                ProgressView()
            } else {
                Button("Cancel") { packs.cancel(row.id) }
                    .buttonStyle(.bordered)
                    .harnessControl(id: "knowledge.pack.cancel.\(row.id)") { packs.cancel(row.id) }
            }
        } else if row.installed {
            Button("Remove", role: .destructive) { packs.remove(row.id) }
                .buttonStyle(.bordered)
                .harnessControl(id: "knowledge.pack.remove.\(row.id)") { packs.remove(row.id) }
        } else if row.unusable == nil, packs.catalog.contains(where: { $0.id == row.id }) {
            Button("Download") { packs.download(row.id) }
                .buttonStyle(.borderedProminent)
                .harnessControl(id: "knowledge.pack.download.\(row.id)") { packs.download(row.id) }
        }
    }
}
