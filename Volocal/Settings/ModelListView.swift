import SwiftUI
import UniformTypeIdentifiers

/// Files picker for GGUF models (`UIDocumentPickerViewController`, `.data`, opened in place so the store copies it under
/// a security-scoped URL).
struct GGUFDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
        p.allowsMultipleSelection = false
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: GGUFDocumentPicker
        init(_ p: GGUFDocumentPicker) { parent = p }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { parent.onPick(u) } else { parent.onCancel() }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.onCancel() }
    }
}

/// S02 model manager page: storage and memory budget, downloads in progress (progress bar, pause, cancel, resume), models on
/// this device with size, parameters, context, RAM use and fit badge (use / delete), recommended models for this phone,
/// Hugging Face search and "Import GGUF" from Files with an optional sha256 to verify.
struct ModelListView: View {
    @ObservedObject var model: BrainSettingsModel
    @ObservedObject private var store: LocalModelStore
    @ObservedObject private var downloader: ModelDownloader
    @State private var picking = false
    @State private var verifyHash = ""

    init(model: BrainSettingsModel) {
        self.model = model
        self.store = model.store
        self.downloader = model.downloader
    }

    var body: some View {
        BrainScroll {
            storageSection
            if !model.pendingDownloads.isEmpty { downloadsSection }
            downloadedSection
            recommendedSection
            BrainSection("Online") {
                Button { model.page = .hf } label: {
                    HStack { Label("Search Hugging Face", systemImage: "magnifyingglass"); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                }
                .buttonStyle(.plain)
                .harnessControl(id: "brain.hf.open") { model.page = .hf }
            }
            importSection
        }
        .task { store.refresh(); await store.fillMetadata() }
        .sheet(isPresented: $picking) {
            GGUFDocumentPicker(onPick: { url in picking = false; importFile(url) }, onCancel: { picking = false })
        }
    }

    // MARK: Sections

    private var storageSection: some View {
        BrainSection("Storage and memory") {
            row("Models on this phone", BrainSettingsModel.bytes(store.totalBytes))
            if store.partialBytes > 0 { row("Unfinished downloads", BrainSettingsModel.bytes(store.partialBytes)) }
            row("Free storage", BrainSettingsModel.bytes(ModelFileStore.freeForImportantUsage()))
            row("Memory for the model", "\(Int(MemoryBudget.mb(MemoryBudget.ceiling()))) MB budget")
        }
    }

    private var downloadsSection: some View {
        BrainSection("Downloads") {
            ForEach(model.pendingDownloads) { it in
                DownloadRowView(model: model, item: it)
            }
        }
    }

    private var downloadedSection: some View {
        BrainSection("On this phone") {
            ForEach(store.records) { r in
                let f = model.fit(r)
                let active = model.isActive(r)
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(r.displayName).font(.headline).lineLimit(1)
                            if active { Text("In use").font(.caption2.weight(.semibold)).foregroundStyle(.green) }
                        }
                        Text(detail(r)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        HStack(spacing: 6) {
                            FitBadge(fit: f)
                            Text("about \(Int(f.needMB)) MB of memory at \(model.nCtx) ctx").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if !active {
                        Button { Task { await model.activate(r) } } label: { Text("Use").font(.subheadline.weight(.semibold)) }
                            .buttonStyle(.borderless)
                            .disabled(f.fit == .wontFit || model.activating != nil)
                            .harnessControl(id: "model.select.\(r.uiID)") { Task { await model.activate(r) } }
                    }
                    Button(role: .destructive) { Task { await model.delete(r) } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .harnessControl(id: "model.delete.\(r.uiID)") { Task { await model.delete(r) } }
                }
                .accessibilityElement(children: .contain)
                // Swipe the row left to delete it (the trash button does the same).
                .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { v in
                    if v.translation.width < -120, abs(v.translation.height) < 40 { Task { await model.delete(r) } }
                })
                .harnessControl(id: "model.swipe.\(r.uiID)") { Task { await model.delete(r) } }
            }
            if store.records.isEmpty { Text("No models yet").foregroundStyle(.secondary) }
        }
    }

    private var recommendedSection: some View {
        let entries = model.tierEntries().filter { !model.isDownloaded($0.id) }
            .sorted { a, b in
                if (a.id == model.catalog.defaultID) != (b.id == model.catalog.defaultID) { return a.id == model.catalog.defaultID }
                return a.sizeBytes < b.sizeBytes
            }
        return BrainSection("Recommended for this phone") {
            ForEach(entries) { e in
                let f = model.fit(e)
                let busy = model.download(e.id).map { !$0.state.isTerminal } ?? false
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(e.displayName).font(.headline).lineLimit(1)
                        Text("\(e.quant) · \(BrainSettingsModel.bytes(e.sizeBytes)) · needs \(Int(f.needMB)) MB of memory").font(.caption).foregroundStyle(.secondary)
                        FitBadge(fit: f)
                    }
                    Spacer(minLength: 4)
                    Button { model.downloadCatalog(e) } label: {
                        Label(busy ? "Downloading" : "Download", systemImage: "arrow.down.circle").font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy || f.fit == .wontFit)
                    .harnessControl(id: "model.download.\(ModelRecord.uiID(e.id))") { model.downloadCatalog(e) }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private var importSection: some View {
        BrainSection("Import") {
            TextField("sha256 to verify (optional)", text: $verifyHash)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.system(.footnote, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .harnessControl(id: "models.import.sha256", text: $verifyHash)
            Button { picking = true } label: { Label("Import GGUF from Files", systemImage: "square.and.arrow.down") }
                .disabled(store.isImporting)
                .harnessControl(id: "models.import.pick") { picking = true }
            if let p = store.importProgress {
                ProgressView(value: p) { Text("Importing \(Int(p * 100))%").font(.caption) }
            }
            Button("Cancel import") { store.cancelImport() }
                .disabled(!store.isImporting)
                .harnessControl(id: "models.import.cancel") { store.cancelImport() }
        }
    }

    // MARK: Helpers

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }
    }

    private func detail(_ r: ModelRecord) -> String {
        var parts = [r.origin.rawValue, BrainSettingsModel.bytes(r.sizeBytes)]
        if let p = r.paramsLabel { parts.append(p) }
        if let m = r.ggufMeta { parts.append(m.arch); if m.nCtxTrain > 0 { parts.append("trained for \(m.nCtxTrain) ctx") } }
        return parts.joined(separator: " · ")
    }

    private func importFile(_ url: URL) {
        let hash = verifyHash
        Task { await model.importModel(from: url, sha256: hash) }
    }
}

/// One download: file name, state, progress bar, bytes, speed/ETA and pause / cancel / resume. Shown in the model manager's
/// Downloads section and, while a file is being fetched, under that file's row on the Hugging Face repository page.
struct DownloadRowView: View {
    @ObservedObject var model: BrainSettingsModel
    let item: DownloadItem

    var body: some View {
        let it = item
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(it.spec.file).font(.subheadline).lineLimit(1)
                Spacer()
                Text(Self.stateText(it)).font(.caption).foregroundStyle(it.error != nil ? Color.red : Color.secondary)
            }
            ProgressView(value: it.progress)
            HStack {
                Text("\(BrainSettingsModel.bytes(it.bytes)) of \(BrainSettingsModel.bytes(it.total))").font(.caption).foregroundStyle(.secondary)
                if it.state == .downloading, it.speedBps > 0 {
                    Text("\(BrainSettingsModel.bytes(Int64(it.speedBps)))/s").font(.caption).foregroundStyle(.secondary)
                    if let eta = it.etaSeconds { Text(Self.eta(eta)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                controls(it)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func controls(_ it: DownloadItem) -> some View {
        if it.state.isTerminal || it.state == .paused {
            Button { model.resume(it.id) } label: { Label(it.bytes > 0 ? "Resume" : "Retry", systemImage: "play.fill").font(.caption) }
                .buttonStyle(.borderless)
                .harnessControl(id: "download.resume.\(ModelRecord.uiID(it.id))") { model.resume(it.id) }
        } else {
            Button { model.pause(it.id) } label: { Label("Pause", systemImage: "pause.fill").font(.caption) }
                .buttonStyle(.borderless)
                .harnessControl(id: "download.pause.\(ModelRecord.uiID(it.id))") { model.pause(it.id) }
            Button(role: .destructive) { model.cancel(it.id) } label: { Label("Cancel", systemImage: "xmark").font(.caption) }
                .buttonStyle(.borderless)
                .harnessControl(id: "download.cancel.\(ModelRecord.uiID(it.id))") { model.cancel(it.id) }
        }
    }

    static func stateText(_ it: DownloadItem) -> String {
        switch it.state {
        case .failed(let e): return "failed: \(e)"
        case .cancelled: return it.bytes > 0 ? "paused at \(Int(it.progress * 100))%" : "cancelled"
        default: return "\(it.state.label) \(Int(it.progress * 100))%"
        }
    }

    static func eta(_ s: Double) -> String {
        s >= 3600 ? String(format: "%.1f h", s / 3600) : s >= 60 ? "\(Int(s / 60)) min" : "\(Int(s)) s"
    }
}
