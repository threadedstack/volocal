import SwiftUI

/// Strings of the Memory tab (kept apart from the view so tests can read them).
enum MemoryCopy {
    static let about = "Every turn of the conversation is saved as text on this iPhone, so it continues where it stopped. Volocal never uploads it; only a remote server you set up in Remote receives the conversation it answers. No audio and no pictures are kept."
    static let eraseDetail = "Deletes every saved turn, note and summary, and empties the current conversation. This cannot be undone."

    static let recallDetail = "Before each reply Volocal looks through the saved conversation for what fits your words and shows the AI the earlier exchanges that match, as many as fit in the room the conversation has left and in the wait you accept. When a remote server answers, it receives those lines too."

    static let waitDetail = "The longest you accept the AI reading memory before it starts to reply. Automatic follows how long this AI takes to start answering normally. Recalled memory is cut to what the AI can read in that time."

    static let summariseDetail = "Day summaries are written once a day is over. Period summaries fold everything older into one summary per period, counted from your first saved turn. A period that is already summarised stays as it is when you change this."

    static let searchDetail = "A 37 MB model that lets search find a past turn by its meaning, not only by its words. It runs on this iPhone. Without it search uses the words alone."

    static func searchState(_ s: EmbedderModel.State) -> String {
        switch s {
        case .notDownloaded: return "Not downloaded"
        case .downloading: return "Downloading…"
        case .ready: return "Ready"
        case .failed(let why): return "Download failed: \(why)"
        }
    }

    static func statsLine(_ s: TimelineStats) -> String {
        guard s.turns > 0, let first = s.firstTurn else { return "Nothing saved yet" }
        var parts = ["\(s.turns) \(s.turns == 1 ? "turn" : "turns") since \(first.formatted(date: .abbreviated, time: .omitted))"]
        if s.notes > 0 { parts.append("\(s.notes) \(s.notes == 1 ? "note" : "notes")") }
        if s.summaries > 0 { parts.append("\(s.summaries) \(s.summaries == 1 ? "summary" : "summaries")") }
        parts.append(ByteCountFormatter.string(fromByteCount: s.bytesOnDisk, countStyle: .file))
        return parts.joined(separator: " · ")
    }
}

/// The Memory tab: what is saved of the conversation, automatic recall, the search model and Erase memory.
struct MemorySettingsView: View {
    @ObservedObject private var timeline: TimelineRecorder
    @ObservedObject private var search: EmbedderModel
    @ObservedObject private var store: SettingsStore
    @State private var confirming: Bool
    @State private var erasing = false
    /// The wait is typed in by the user (otherwise it is automatic). Starts from the saved setting.
    @State private var manualWait: Bool
    @State private var waitEntry = ""
    @ObservedObject private var status = RecallStatus.shared

    init(timeline: TimelineRecorder = .shared, search: EmbedderModel = .shared, store: SettingsStore = .shared, confirming: Bool = false) {
        self.timeline = timeline
        self.search = search
        self.store = store
        _confirming = State(initialValue: confirming)
        _manualWait = State(initialValue: store.memory.longestWaitSeconds != nil)
        _waitEntry = State(initialValue: store.memory.longestWaitSeconds.map { String($0) } ?? "")
    }

    private func erase() {
        guard !erasing else { return }
        erasing = true
        Task {
            await timeline.erase()
            erasing = false
            confirming = false
        }
    }

    /// Automatic: the wait follows the model's normal first-word delay. Manual starts from the wait in force now.
    private func setAutomaticWait(_ automatic: Bool) {
        manualWait = !automatic
        if automatic { store.memory.longestWaitSeconds = nil; return }
        if let now = status.autoWait { store.memory.longestWaitSeconds = now; waitEntry = String(now) } else { waitEntry = "" }
    }

    private func cycleSummariseEvery() {
        let all = RollupPeriod.allCases
        let i = all.firstIndex(of: store.memory.summariseEvery) ?? 0
        store.memory.summariseEvery = all[(i + 1) % all.count]
    }

    /// The typed number of seconds: kept only when it is above zero.
    private var waitText: Binding<String> {
        Binding(get: { waitEntry }, set: { text in
            waitEntry = text
            if let v = Double(text.replacingOccurrences(of: ",", with: ".")), v > 0, v.isFinite { store.memory.longestWaitSeconds = v }
        })
    }

    var body: some View {
        List {
            Section {
                Text(MemoryCopy.statsLine(timeline.stats)).accessibilityIdentifier("memory.stats")
                if timeline.writeErrors > 0 {
                    Text("\(timeline.writeErrors) \(timeline.writeErrors == 1 ? "turn" : "turns") could not be saved.")
                        .font(.footnote).foregroundStyle(.red).accessibilityIdentifier("memory.writeErrors")
                }
            } header: {
                Text("Saved conversation")
            } footer: {
                Text(MemoryCopy.about)
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                Toggle("Automatic recall", isOn: Binding(get: { store.memory.autoRecall }, set: { store.memory.autoRecall = $0 }))
                    .harnessControl(id: "memory.recall") { store.memory.autoRecall.toggle() }
                Toggle("Automatic wait", isOn: Binding(get: { !manualWait }, set: { setAutomaticWait($0) }))
                    .harnessControl(id: "memory.wait.auto") { setAutomaticWait(manualWait) }
                TextField(manualWait ? "Seconds" : "Automatic", text: waitText)
                    .keyboardType(.decimalPad)
                    .disabled(!manualWait)
                    .harnessControl(id: "memory.wait.seconds", text: waitText)
            } footer: {
                Text(MemoryCopy.recallDetail + " " + MemoryCopy.waitDetail)
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                Button { cycleSummariseEvery() } label: {
                    HStack { Text("Summarise history every"); Spacer(); Text(store.memory.summariseEvery.label).foregroundStyle(.secondary) }
                }
                .harnessControl(id: "memory.summariseEvery") { cycleSummariseEvery() }
            } header: {
                Text("History")
            } footer: {
                Text(MemoryCopy.summariseDetail)
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                LabeledContent("Search model") {
                    Text(MemoryCopy.searchState(search.state)).accessibilityIdentifier("memory.search.state")
                }
                switch search.state {
                case .ready:
                    Button("Remove", role: .destructive) { Task { await search.remove() } }
                        .harnessControl(id: "memory.search.remove") { Task { await search.remove() } }
                case .downloading:
                    EmptyView()
                case .notDownloaded, .failed:
                    Button("Download") { Task { await search.download() } }
                        .harnessControl(id: "memory.search.download") { Task { await search.download() } }
                }
            } header: {
                Text("Search")
            } footer: {
                Text(MemoryCopy.searchDetail)
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                if confirming {
                    Button("Erase everything", role: .destructive) { erase() }
                        .harnessControl(id: "memory.erase.confirm") { erase() }
                        .disabled(erasing)
                    Button("Cancel") { confirming = false }
                        .harnessControl(id: "memory.erase.cancel") { confirming = false }
                } else {
                    Button("Erase memory", role: .destructive) { confirming = true }
                        .harnessControl(id: "memory.erase") { confirming = true }
                }
            } footer: {
                Text(MemoryCopy.eraseDetail)
            }
            .listRowBackground(Color.white.opacity(0.06))
        }
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .foregroundStyle(.white)
        .task {
            search.refresh()
            await timeline.refreshStats()
        }
        .accessibilityIdentifier("settings.content.memory")
    }
}
