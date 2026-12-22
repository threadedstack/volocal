import SwiftUI

/// S02: Hugging Face search. Type to search GGUF chat models, open a repository to see its files with size and memory fit,
/// and download one (checksum from the repository, resumable).
struct HFSearchView: View {
    @ObservedObject var model: BrainSettingsModel
    @ObservedObject private var downloader: ModelDownloader

    init(model: BrainSettingsModel) {
        self.model = model
        self.downloader = model.downloader
    }

    var body: some View {
        BrainScroll {
            BrainSection {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search models, e.g. gemma 1b", text: $model.query)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.search)
                        .onSubmit { Task { await model.search() } }
                        .harnessControl(id: "hf.search", text: $model.query)
                    if model.hfSearching { ProgressView() }
                }
                Button { Task { await model.search() } } label: { Label("Search", systemImage: "arrow.clockwise") }
                    .disabled(model.hfSearching)
                    .harnessControl(id: "hf.search.go") { Task { await model.search() } }
                if let e = model.hfError {
                    Text(e).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("hf.error")
                }
            }
            if let repo = model.hfRepo { repoSection(repo) } else { resultsSection }
        }
        .task { if model.hfResults.isEmpty && model.hfRepo == nil { await model.search() } }
    }

    private var resultsSection: some View {
        BrainSection("Models") {
            ForEach(model.hfResults) { m in
                Button { Task { await model.openRepo(m.id) } } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(m.id).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if m.gated { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange) }
                        }
                        Text("\(Self.count(m.downloads)) downloads · \(Self.count(m.likes)) likes" + (m.gguf?.architecture.map { " · \($0)" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .harnessControl(id: "hf.repo.\(ModelRecord.uiID(m.id))") { Task { await model.openRepo(m.id) } }
            }
            if model.hfNext != nil {
                Button { Task { await model.loadMore() } } label: { Text("Load more") }
                    .disabled(model.hfSearching)
                    .harnessControl(id: "hf.more") { Task { await model.loadMore() } }
            }
            if model.hfResults.isEmpty && !model.hfSearching && model.hfError == nil {
                Text("No models found").foregroundStyle(.secondary)
            }
        }
    }

    private func repoSection(_ repo: String) -> some View {
        BrainSection {
            HStack {
                Text(repo).font(.headline).lineLimit(1)
                Spacer()
                Button { model.closeRepo() } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .harnessControl(id: "hf.repo.close") { model.closeRepo() }
            }
            if model.hfFilesLoading { ProgressView() }
            ForEach(model.hfFiles) { f in
                let fit = model.fit(hfFile: f)
                let did = "\(repo)/\(f.path)"
                let busy = model.download(did).map { !$0.state.isTerminal } ?? false
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(f.path).font(.footnote).lineLimit(2)
                        HStack(spacing: 6) {
                            if let q = f.quant { Text(q).font(.caption.weight(.semibold)) }
                            Text(f.size > 0 ? BrainSettingsModel.bytes(f.size) : "size unknown").font(.caption).foregroundStyle(.secondary)
                            FitBadge(fit: fit)
                        }
                    }
                    Spacer(minLength: 4)
                    if model.isDownloaded(did) {
                        Text("On phone").font(.caption).foregroundStyle(.green)
                    }
                    Button { model.downloadHF(repo: repo, file: f) } label: {
                        Label(busy ? "Downloading" : "Download", systemImage: "arrow.down.circle").font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy || model.isDownloaded(did) || fit.fit == .wontFit)
                    .harnessControl(id: "hf.download.\(ModelRecord.uiID(f.path))") { model.downloadHF(repo: repo, file: f) }
                }
                // The download's progress and its pause / resume / cancel stay under the file that was started.
                if let it = model.download(did), it.state != .done { DownloadRowView(model: model, item: it) }
            }
            if !model.hfFilesLoading && model.hfFiles.isEmpty && model.hfError == nil { Text("No GGUF files in this repository").foregroundStyle(.secondary) }
        }
    }

    static func count(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3) : "\(n)"
    }
}
