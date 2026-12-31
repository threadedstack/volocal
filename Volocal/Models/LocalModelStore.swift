import Foundation
import CryptoKit
import Combine

private let logger = VLog.logger("models")

extension Notification.Name {
    /// Posted after a model file was imported, deleted or finished downloading (UnifiedModelManager re-checks the default).
    static let modelFilesChanged = Notification.Name("volocal.modelFilesChanged")
}

/// The LLM as the store sees it: which file is resident, and how to unload it or move to another. `LLMManager` conforms.
@MainActor
protocol ActiveModelHost: AnyObject {
    var activeModelFile: String? { get }
    func unloadActive()
    func activate(path: String) async throws
}

extension LLMManager: ActiveModelHost {
    var activeModelFile: String? { effectiveModelID }
    func unloadActive() { unloadModel(); forgetWanted() }
    func activate(path: String) async throws { try await swapModel(path: path) }
}

enum ModelStoreError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case notAGGUF
    case invalid(String)
    case unreadable(String)
    case notEnoughSpace(needMB: Int64, freeMB: Int64)
    case checksumMismatch(expected: String, actual: String)
    case busy
    case cancelled
    case unknownModel(String)
    case unsafePath(String)
    case noProjector(String)

    var description: String { errorDescription ?? "model error" }
    var errorDescription: String? {
        switch self {
        case .notAGGUF: return "not a GGUF file (bad magic)"
        case .invalid(let why): return "invalid GGUF: \(why)"
        case .unreadable(let why): return "cannot read the file: \(why)"
        case .notEnoughSpace(let need, let free): return "not enough storage: need \(need) MB, \(free) MB free"
        case .checksumMismatch(let e, let a): return "sha256 mismatch: expected \(e.prefix(12))..., got \(a.prefix(12))..."
        case .busy: return "another import is running"
        case .cancelled: return "import cancelled"
        case .unknownModel(let id): return "no such model: \(id)"
        case .noProjector(let id): return "\(id) has no vision projector"
        case .unsafePath(let p): return "refusing to touch \(p): not a regular file inside the models folder"
        }
    }
}

/// D04: every model on the device (preset, Hugging Face download, imported file) as a persisted `ModelRecord`; GGUF import
/// from the Files picker or a container path; path-safe delete with unload and fallback; storage usage.
///
/// Layout under `Documents/models`: `hf/<author>/<repo>/<file>` (D03 downloads), `local/<sanitized>` (imports), and the legacy
/// flat default. Records persist as JSON with relative paths only.
@MainActor
final class LocalModelStore: ObservableObject {
    static let shared = LocalModelStore(observeDownloads: true)

    @Published private(set) var records: [ModelRecord] = []
    /// 0...1 while an import copies, nil otherwise.
    @Published private(set) var importProgress: Double?
    @Published private(set) var isImporting = false
    @Published private(set) var partialBytes: Int64 = 0

    let files: ModelFileStore
    private let file: URL
    private let readMeta: @Sendable (String, Bool) throws -> GGUFMetadata
    private let cachedMeta: @Sendable (String) -> GGUFMetadata?
    private let freeSpace: @Sendable () -> Int64
    private let defaultModelPath: () -> String?
    /// Called after a delete so a persisted "active model" naming the removed file reverts to the default (empty id).
    private let forgetActive: @MainActor (ModelRecord) -> Void
    private let catalog: ModelCatalog
    private let cancelFlag = CancelFlag()
    private var downloadsBag: AnyCancellable?
    private let injectedDownloader: ModelDownloader?
    /// The downloader that fetches projectors (the shared one unless a test injects its own).
    private var downloader: ModelDownloader { injectedDownloader ?? .shared }
    weak var host: ActiveModelHost?

    static let minFreeAfterImport: Int64 = 200 * 1024 * 1024
    static let chunk = 4 * 1024 * 1024

    init(files: ModelFileStore = .shared,
         file: URL? = nil,
         catalog: ModelCatalog = .bundled,
         readMeta: @escaping @Sendable (String, Bool) throws -> GGUFMetadata = { try GGUFInfoStore.shared.metadata(path: $0, trusted: $1) },
         cachedMeta: @escaping @Sendable (String) -> GGUFMetadata? = { GGUFInfoStore.shared.isCached(path: $0) ? try? GGUFInfoStore.shared.metadata(path: $0, trusted: true) : nil },
         freeSpace: @escaping @Sendable () -> Int64 = { ModelFileStore.freeForImportantUsage() },
         defaultModelPath: @escaping () -> String? = { ModelRegistry.llmModelPath },
         forgetActive: @escaping @MainActor (ModelRecord) -> Void = { r in
             let s = SettingsStore.shared
             if s.activeModelID == r.fileName || s.activeModelID == r.id { s.activeModelID = "" }
         },
         observeDownloads: Bool = false,
         downloader: ModelDownloader? = nil) {
        self.injectedDownloader = downloader
        self.files = files
        self.file = file ?? ModelSentinel.defaultDirectory.appendingPathComponent("models.json")
        self.catalog = catalog
        self.readMeta = readMeta; self.cachedMeta = cachedMeta; self.freeSpace = freeSpace; self.defaultModelPath = defaultModelPath; self.forgetActive = forgetActive
        try? FileManager.default.createDirectory(at: self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: self.file), let s = try? JSONDecoder().decode(Persisted.self, from: d) { records = s.records }
        if observeDownloads {
            downloadsBag = (downloader ?? ModelDownloader.shared).$downloads.map { $0.filter { $0.state == .done } }
                .removeDuplicates { $0.count == $1.count }.dropFirst()
                .sink { [weak self] done in self?.downloadsFinished(done) }
        }
        refresh()
    }

    private struct Persisted: Codable { var version = 1; var records: [ModelRecord] }

    // MARK: Names and paths

    /// A file name that is safe to create under `local/`: last path component only, `[A-Za-z0-9._+()-]`, no leading dots,
    /// `.gguf` extension, at most 120 characters. `../../x.gguf` -> `x.gguf`.
    nonisolated static func sanitize(_ raw: String) -> String {
        var name = (raw.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        name = String(name.unicodeScalars.map { c in
            (c.isASCII && (c.properties.isAlphabetic || ("0123456789._+()-".unicodeScalars.contains(c)))) ? Character(c) : "_"
        })
        while name.hasPrefix(".") { name.removeFirst() }
        var stem = name
        if stem.lowercased().hasSuffix(".gguf") { stem = String(stem.dropLast(5)) }
        stem = String(stem.prefix(120))
        if stem.isEmpty || stem.allSatisfy({ $0 == "_" }) { stem = "model" }
        return stem + ".gguf"
    }

    /// `relativePath` -> absolute URL, only when it stays inside `root` after resolving symlinks and is a regular `.gguf`
    /// file (not a symlink, directory or device).
    nonisolated static func safeURL(relativePath: String, root: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\0"),
              !relativePath.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0.isEmpty || $0 == "." }),
              relativePath.lowercased().hasSuffix(".gguf") else { return nil }
        let url = root.appendingPathComponent(relativePath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), attrs[.type] as? FileAttributeType == .typeRegular else { return nil }
        let base = root.resolvingSymlinksInPath().path
        let resolved = url.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
        return url
    }

    func url(for r: ModelRecord) -> URL { files.root.appendingPathComponent(r.relativePath) }
    func record(id key: String) -> ModelRecord? {
        records.first { $0.id == key || $0.uiID == key || $0.fileName == key || $0.relativePath == key }
    }
    func record(fileName: String) -> ModelRecord? { records.first { $0.fileName == fileName } }

    var totalBytes: Int64 { records.reduce(0) { $0 + $1.sizeBytes } }

    // MARK: Reconcile

    /// Rebuilds the record list from the files on disk: new files get a record, records whose file vanished are dropped,
    /// existing records keep their `addedAt`, template choice and metadata. Also removes orphaned `.resume` / `.part.json` /
    /// `.importing` leftovers.
    func refresh() {
        if !isImporting { cleanOrphans() }
        let found = files.scan()
        partialBytes = found.filter(\.isPartial).reduce(0) { $0 + $1.bytes }
        var out: [ModelRecord] = []
        // Projector files (`mmproj` GGUFs under `hf/`) are companions of a model, never models themselves.
        let projectorFiles = found.filter { !$0.isPartial && Self.isProjectorFile($0.relativePath) }
        // The search embedding model (context plan 4.9) is not a chat model either.
        for e in found where !e.isPartial && !Self.isProjectorFile(e.relativePath) && !EmbedderModel.isEmbedderFile(e.relativePath) {
            let rel = e.relativePath
            var r = records.first { $0.relativePath == rel } ?? makeRecord(rel: rel, bytes: e.bytes)
            r.sizeBytes = e.bytes
            pairProjector(&r, onDisk: projectorFiles)
            if r.ggufMeta == nil, let m = cachedMeta(files.root.appendingPathComponent(rel).path) { r.ggufMeta = m; r.params = m.nParams }
            out.append(r)
        }
        out.sort { ($0.origin.rawValue, $0.displayName.lowercased()) < ($1.origin.rawValue, $1.displayName.lowercased()) }
        if out != records { records = out; persist() }
    }

    /// Any `mmproj` GGUF, wherever it sits (downloaded under `hf/` or dropped into `local/`): never a chat model.
    nonisolated static func isProjectorFile(_ relativePath: String) -> Bool { HFParse.isMMProj(relativePath) }

    /// V01 pairing: a catalog model takes its entry's `mmproj`; otherwise a record without a projector takes PocketPal's default
    /// among the projector files already sitting next to it. A recorded pairing is never replaced (the user or the download
    /// that fetched it chose it).
    private func pairProjector(_ r: inout ModelRecord, onDisk projectors: [ModelFileStore.Entry]) {
        if r.origin == .preset, let m = catalog.entry(id: r.id)?.mmproj {
            r.mmprojRelativePath = m.relativePath; r.mmprojSizeBytes = m.sizeBytes; r.mmprojSHA256 = m.sha256
            return
        }
        guard r.mmprojRelativePath == nil, r.relativePath.hasPrefix("hf/") else { return }
        let dir = (r.relativePath as NSString).deletingLastPathComponent
        let beside = projectors.filter { ($0.relativePath as NSString).deletingLastPathComponent == dir }
            .map { HFFile(path: ($0.relativePath as NSString).lastPathComponent, size: $0.bytes, sha256: nil) }
        guard let p = HFParse.defaultProjector(for: r.fileName, in: beside) else { return }
        r.mmprojRelativePath = dir + "/" + p.path; r.mmprojSizeBytes = p.size
    }

    /// A model download finished: reconcile, then record the projector it was queued with (the spec's companion).
    private func downloadsFinished(_ done: [DownloadItem]) {
        refresh()
        var changed = false
        for it in done {
            guard let p = it.spec.companions?.first(where: { HFParse.isMMProj($0.file) }),
                  let i = records.firstIndex(where: { $0.relativePath == files.relativePath(repo: it.spec.repo, file: it.spec.file) }) else { continue }
            let rel = files.relativePath(repo: p.repo, file: p.file)
            guard records[i].mmprojRelativePath != rel || records[i].mmprojSHA256 != p.sha256 else { continue }
            records[i].mmprojRelativePath = rel; records[i].mmprojSizeBytes = p.size; records[i].mmprojSHA256 = p.sha256
            changed = true
        }
        if changed { persist() }
    }

    private func makeRecord(rel: String, bytes: Int64) -> ModelRecord {
        let name = (rel as NSString).lastPathComponent
        let parts = rel.split(separator: "/").map(String.init)
        var repo: String?
        if parts.first == "hf", parts.count >= 4 { repo = parts[1] + "/" + parts[2] }
        if let e = catalog.entries.first(where: { $0.hfFilename == name && (repo == nil || $0.hfRepo == repo) }) {
            return ModelRecord(id: e.id, origin: .preset, displayName: e.displayName, relativePath: rel, sizeBytes: bytes,
                               params: UInt64(max(e.params, 0)), chatTemplateID: nil, ggufMeta: nil, addedAt: Date())
        }
        if let repo {
            let file = parts.dropFirst(3).joined(separator: "/")
            return ModelRecord(id: "\(repo)/\(file)", origin: .hf, displayName: Self.stem(name), relativePath: rel, sizeBytes: bytes,
                               params: nil, chatTemplateID: nil, ggufMeta: nil, addedAt: Date())
        }
        return ModelRecord(id: parts.first == "local" ? rel : "local/\(name)", origin: .local, displayName: Self.stem(name), relativePath: rel,
                           sizeBytes: bytes, params: nil, chatTemplateID: nil, ggufMeta: nil, addedAt: Date())
    }

    nonisolated private static func stem(_ n: String) -> String { n.lowercased().hasSuffix(".gguf") ? String(n.dropLast(5)) : n }

    private func cleanOrphans() {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: files.root, includingPropertiesForKeys: nil) else { return }
        var removed = 0
        for case let u as URL in e {
            let p = u.path
            let orphan = p.hasSuffix(".resume") || p.hasSuffix(".importing")
                || (p.hasSuffix(".part.json") && !fm.fileExists(atPath: String(p.dropLast(5))))
            if orphan, (try? fm.removeItem(at: u)) != nil { removed += 1 }
        }
        if removed > 0 { logger.info("[models] orphan cleanup removed=\(removed)") }
    }

    /// Reads (and caches) GGUF metadata for records that have none yet. Files from the catalog are trusted, the rest go
    /// through the untrusted-file sentinel. Failures leave the record without metadata.
    func fillMetadata() async {
        for r in records where r.ggufMeta == nil {
            let path = url(for: r).path
            let trusted = r.origin == .preset
            let read = readMeta
            let m = await Task.detached { try? read(path, trusted) }.value
            guard let m, let i = records.firstIndex(where: { $0.id == r.id }) else { continue }
            records[i].ggufMeta = m; records[i].params = m.nParams
        }
        persist()
    }

    private func persist() {
        guard let d = try? JSONEncoder().encode(Persisted(records: records)) else { return }
        do { try d.write(to: file, options: .atomic) } catch { logger.warning("[models] persist failed: \(error.localizedDescription)") }
    }

    /// R3-22/D06: remember the template verdict of the model that just loaded (matched by file name).
    func recordTemplateVerdict(fileName: String, verdict: TemplateVerdict) {
        guard let i = records.firstIndex(where: { $0.fileName == fileName }), records[i].templateVerdict != verdict else { return }
        records[i].templateVerdict = verdict
        persist()
    }

    func setChatTemplate(id: String, templateID: String?) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].chatTemplateID = templateID
        persist()
    }

    /// V04b: override (or with nil, clear) the model's native tool format; ids are `ToolFormatResolver.ids`.
    func setToolFormat(id: String, formatID: String?) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        if let f = formatID, !ToolFormatResolver.ids.contains(f) {
            logger.warning("[tool] unknown format override \"\(f)\" for \(id) ignored")
            return
        }
        records[i].toolFormat = formatID
        persist()
    }

    // MARK: Vision projector (V01)

    enum ProjectorStatus: String, Sendable { case notNeeded = "not_needed", downloaded, downloading, missing, failed }

    /// The projector file of `r`, only when it is downloaded: a regular `.gguf` inside the models folder. nil for a text-only model or
    /// while the projector is missing or still downloading. V02 loads this path with mtmd.
    func projectorURL(for r: ModelRecord) -> URL? {
        r.mmprojRelativePath.flatMap { Self.safeURL(relativePath: $0, root: files.root) }
    }

    /// PocketPal `getProjectionModelStatus`: `not_needed` (text-only), `downloaded`, `downloading` (queued or running), `failed` (the last
    /// download ended in an error; `downloadProjector(for:)` retries it) or `missing`.
    func projectorStatus(for r: ModelRecord) -> ProjectorStatus {
        guard r.visionCapable else { return .notNeeded }
        if projectorURL(for: r) != nil { return .downloaded }
        if let id = r.mmprojDownloadID, let it = downloader.item(id) {
            if !it.state.isTerminal { return .downloading }
            if case .failed = it.state { return .failed }
        }
        return .missing
    }

    /// Splits `hf/<author>/<repo>/<file...>` into the download spec's repo and file.
    nonisolated static func repoAndFile(ofRelativePath rel: String) -> (repo: String, file: String)? {
        let parts = rel.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[0] == "hf" else { return nil }
        return (parts[1] + "/" + parts[2], parts.dropFirst(3).joined(separator: "/"))
    }

    /// Downloads (or resumes) the projector of `record` through `ModelDownloader` (sha256 verified, stored next to the model) and
    /// returns its download row; an already downloaded projector returns a finished row. A model without a recorded pairing is paired
    /// from its repo's tree first (PocketPal's default projector). Throws `noProjector` for a text-only model.
    /// Idempotent: a running or queued download is returned as is, a failed or cancelled one is queued again (resuming its `.part`), so
    /// this is also the retry, and it works for any installed model whose projector is `missing` or `failed`. `url` overrides the
    /// HF resolve URL (tests).
    @discardableResult
    func downloadProjector(for record: ModelRecord, from url: URL? = nil) async throws -> DownloadItem {
        let r = self.record(id: record.id) ?? record
        var spec: DownloadSpec
        if let rel = r.mmprojRelativePath, let (repo, file) = Self.repoAndFile(ofRelativePath: rel) {
            if let sha = r.mmprojSHA256, let size = r.mmprojSizeBytes, size > 0 {
                spec = DownloadSpec(repo: repo, file: file, size: size, sha256: sha, url: nil)
            } else {
                spec = try await ModelDownloader.spec(repo: repo, file: file, withProjector: false)
            }
        } else if let (repo, file) = Self.repoAndFile(ofRelativePath: r.relativePath) {
            let tree = try await HFClient.shared.tree(repo: repo)
            guard let p = ModelDownloader.projectorSpec(for: (file as NSString).lastPathComponent, repo: repo, in: tree) else { throw ModelStoreError.noProjector(r.id) }
            spec = p
        } else { throw ModelStoreError.noProjector(r.id) }
        guard let i = records.firstIndex(where: { $0.id == r.id }) else { throw ModelStoreError.unknownModel(r.id) }
        let rel = files.relativePath(repo: spec.repo, file: spec.file)
        if records[i].mmprojRelativePath != rel || records[i].mmprojSHA256 != spec.sha256 {
            records[i].mmprojRelativePath = rel; records[i].mmprojSizeBytes = spec.size; records[i].mmprojSHA256 = spec.sha256
            persist()
        }
        if projectorURL(for: records[i]) != nil {
            var done = DownloadItem(spec: spec); done.state = .done; done.bytes = spec.size; done.total = spec.size; done.finalPath = rel
            return done
        }
        spec.url = url
        logger.info("[models] projector download id=\(spec.id) for=\(r.id)")
        return downloader.enqueue(spec)
    }

    // MARK: Import

    func cancelImport() { cancelFlag.set() }

    /// Copies a GGUF into `models/local/`, validates it structurally, reads its metadata once (sentinel-guarded, cached) and
    /// records it. `verifySHA256` (optional) must match the file or the import is rejected. The source is never modified.
    @discardableResult
    func importModel(from source: URL, verifySHA256: String? = nil) async throws -> ModelRecord {
        guard !isImporting else { throw ModelStoreError.busy }
        guard !Self.isProjectorFile(source.lastPathComponent) else { throw ModelStoreError.invalid("this is a vision projector (mmproj), not a chat model") }
        isImporting = true; importProgress = 0; cancelFlag.reset()
        defer { isImporting = false; importProgress = nil }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        // 1. Cheap checks before a single byte is copied.
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: source.path) else { throw ModelStoreError.unreadable("no such file") }
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw ModelStoreError.unreadable("not a regular file") }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let head: Data
        do {
            let h = try FileHandle(forReadingFrom: source)
            defer { try? h.close() }
            head = try h.read(upToCount: 4) ?? Data()
        } catch { throw ModelStoreError.unreadable(error.localizedDescription) }
        guard head.count == 4, Array(head) == GGUFValidator.magic else { throw ModelStoreError.notAGGUF }
        let free = freeSpace()
        guard free >= size + Self.minFreeAfterImport else {
            throw ModelStoreError.notEnoughSpace(needMB: (size + Self.minFreeAfterImport) / 1_048_576, freeMB: free / 1_048_576)
        }

        // 2. Copy to `<dest>.importing` (hashing as it goes), validate, then move into place.
        let dir = files.root.appendingPathComponent("local", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        ModelFileStore.excludeFromBackup(files.root)
        let dest = Self.uniqueDestination(Self.sanitize(source.lastPathComponent), in: dir)
        let tmp = URL(fileURLWithPath: dest.path + ".importing")
        try? fm.removeItem(at: tmp)
        var finalMoved = false
        defer { try? fm.removeItem(at: tmp); if !finalMoved { try? fm.removeItem(at: dest) } }

        let flag = cancelFlag
        let t0 = CFAbsoluteTimeGetCurrent()
        let digest: String
        do {
            digest = try await Task.detached(priority: .userInitiated) { [weak self] in
                try Self.copyHashing(from: source, to: tmp, total: size, cancel: flag) { f in
                    Task { @MainActor in self?.importProgress = f }
                }
            }.value
        } catch let e as ModelStoreError { throw e } catch { throw ModelStoreError.unreadable(error.localizedDescription) }
        if let want = verifySHA256?.trimmingCharacters(in: .whitespaces).lowercased(), !want.isEmpty, want != digest {
            logger.warning("[models] import rejected: sha256 mismatch")
            throw ModelStoreError.checksumMismatch(expected: want, actual: digest)
        }
        do { _ = try await Task.detached { try GGUFValidator.validate(path: tmp.path) }.value }
        catch let e as GGUFError {
            if e == .badMagic { throw ModelStoreError.notAGGUF }
            logger.warning("[models] import rejected: \(e.localizedDescription)")
            throw ModelStoreError.invalid(e.localizedDescription)
        }
        try fm.moveItem(at: tmp, to: dest)
        finalMoved = true
        ModelFileStore.excludeFromBackup(dest)

        // 3. Metadata, once (A04b): sentinel-guarded vocab-only read, cached. A file llama rejects is removed again.
        let read = readMeta
        let meta: GGUFMetadata
        do { meta = try await Task.detached { try read(dest.path, false) }.value }
        catch {
            finalMoved = false
            GGUFInfoStore.shared.forget(path: dest.path)
            logger.warning("[models] import rejected by loader: \(error.localizedDescription)")
            throw ModelStoreError.invalid((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        let rel = "local/" + dest.lastPathComponent
        let stem = Self.stem(dest.lastPathComponent)
        var rec = ModelRecord(id: rel, origin: .local, displayName: stem, relativePath: rel,
                              sizeBytes: size, params: meta.nParams, chatTemplateID: nil, ggufMeta: meta, addedAt: Date(),
                              sha256: digest, verified: (verifySHA256?.isEmpty == false) ? true : nil)
        // A GGUF's own name is only a better label than the file name when it says more than the architecture.
        if let n = meta.name, !n.isEmpty, n.lowercased() != meta.arch.lowercased() { rec.displayName = n }
        records.removeAll { $0.id == rec.id }
        records.append(rec)
        refresh()
        persist()
        NotificationCenter.default.post(name: .modelFilesChanged, object: nil)
        logger.info("[models] imported size=\(size) arch=\(meta.arch) params=\(meta.paramsLabel) name=\(dest.lastPathComponent) ms=\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))")
        return record(id: rec.id) ?? rec
    }

    nonisolated static func uniqueDestination(_ name: String, in dir: URL) -> URL {
        let fm = FileManager.default
        var url = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: url.path) || fm.fileExists(atPath: url.path + ".importing") else { return url }
        let base = stem(name)
        var n = 1
        repeat { url = dir.appendingPathComponent("\(base)-\(n).gguf"); n += 1 } while fm.fileExists(atPath: url.path)
        return url
    }

    /// Streams `source` to `dest` in 4 MB chunks and returns the sha256 of the bytes written.
    nonisolated private static func copyHashing(from source: URL, to dest: URL, total: Int64, cancel: CancelFlag, progress: @escaping @Sendable (Double) -> Void) throws -> String {
        let fm = FileManager.default
        guard fm.createFile(atPath: dest.path, contents: nil) else { throw ModelStoreError.unreadable("cannot create \(dest.lastPathComponent)") }
        let input = try FileHandle(forReadingFrom: source)
        let output = try FileHandle(forWritingTo: dest)
        defer { try? input.close(); try? output.close() }
        var hasher = SHA256()
        var done: Int64 = 0
        var lastReported = -1
        while true {
            if cancel.isSet { throw ModelStoreError.cancelled }
            guard let d = try input.read(upToCount: chunk), !d.isEmpty else { break }
            hasher.update(data: d)
            do { try output.write(contentsOf: d) }
            catch {
                let code = (error as NSError).code
                if code == Int(ENOSPC) || (error as NSError).domain == NSCocoaErrorDomain && code == NSFileWriteOutOfSpaceError {
                    throw ModelStoreError.notEnoughSpace(needMB: total / 1_048_576, freeMB: 0)
                }
                throw error
            }
            done += Int64(d.count)
            let pct = total > 0 ? Int(Double(done) / Double(total) * 100) : 0
            if pct != lastReported { lastReported = pct; progress(Double(pct) / 100) }
        }
        try output.synchronize()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Delete

    struct DeleteOutcome: Equatable {
        var id: String
        var freedBytes: Int64
        var wasActive: Bool
        /// File name of the model the LLM fell back to (nil when nothing was active or no fallback exists).
        var fellBackTo: String?
        /// V01: bytes of the deleted model's projector (included in `freedBytes`); 0 when it had none or another model still uses it.
        var projectorFreedBytes: Int64 = 0
    }

    /// Deletes a model: only a regular `.gguf` inside the models folder is touched. When it is the resident model the LLM
    /// is unloaded first and the default model is loaded in its place (or the LLM stays unloaded when the default itself
    /// is the one deleted). Leftover `.part`, `.part.json` and `.resume` files go with it.
    @discardableResult
    func delete(id key: String) async throws -> DeleteOutcome {
        guard let r = record(id: key) else { throw ModelStoreError.unknownModel(key) }
        guard let url = Self.safeURL(relativePath: r.relativePath, root: files.root) else { throw ModelStoreError.unsafePath(r.relativePath) }
        let wasActive = host?.activeModelFile == r.fileName
        var fellBack: String?
        if wasActive {
            host?.unloadActive()
            if let d = defaultModelPath(), (d as NSString).lastPathComponent != r.fileName, d != url.path {
                do { try await host?.activate(path: d); fellBack = (d as NSString).lastPathComponent }
                catch { logger.error("[models] fallback to default failed: \(error.localizedDescription)") }
            }
        }
        let fm = FileManager.default
        var bytes = files.size(of: url)
        try fm.removeItem(at: url)
        for suffix in [".part", ".part.json", ".resume"] { try? fm.removeItem(atPath: url.path + suffix) }
        GGUFInfoStore.shared.forget(path: url.path)
        records.removeAll { $0.id == r.id }
        let projectorBytes = removeUnusedProjector(of: r)
        bytes += projectorBytes
        pruneEmptyDirectories(from: url.deletingLastPathComponent())
        refresh()
        persist()
        forgetActive(r)
        NotificationCenter.default.post(name: .modelFilesChanged, object: nil)
        logger.info("[models] deleted id=\(r.id) freed=\(bytes) projector=\(projectorBytes) active=\(wasActive) fallback=\(fellBack ?? "none")")
        return DeleteOutcome(id: r.id, freedBytes: bytes, wasActive: wasActive, fellBackTo: fellBack, projectorFreedBytes: projectorBytes)
    }

    /// V01 delete cascade: removes `r`'s projector (file, partial download, any queued or running download) unless another record
    /// still pairs with it, and prunes the projector's repo folder when it is left empty. `r` must already be out of `records`. Returns the bytes freed.
    private func removeUnusedProjector(of r: ModelRecord) -> Int64 {
        guard let rel = r.mmprojRelativePath, !records.contains(where: { $0.mmprojRelativePath == rel }) else { return 0 }
        if let id = r.mmprojDownloadID, let it = downloader.item(id), !it.state.isTerminal { downloader.cancel(id: id) }
        let fm = FileManager.default
        let target = files.root.appendingPathComponent(rel)
        let bytes = files.size(of: target)
        if let url = Self.safeURL(relativePath: rel, root: files.root) {
            try? fm.removeItem(at: url)
            GGUFInfoStore.shared.forget(path: url.path)
        }
        for suffix in [".part", ".part.json", ".resume"] { try? fm.removeItem(atPath: target.path + suffix) }
        pruneEmptyDirectories(from: target.deletingLastPathComponent())
        return bytes
    }

    /// Removes now-empty `hf/<author>/<repo>` folders (never the `models`, `hf` or `local` roots).
    private func pruneEmptyDirectories(from start: URL) {
        let fm = FileManager.default
        let keep = Set([files.root.path, files.root.appendingPathComponent("hf").path, files.root.appendingPathComponent("local").path])
        var dir = start
        while !keep.contains(dir.path), dir.path.hasPrefix(files.root.path),
              (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
            try? fm.removeItem(at: dir)
            dir = dir.deletingLastPathComponent()
        }
    }

    // MARK: Reporting

    var json: [String: Any] {
        ["models": records.map { r -> [String: Any] in
            var j = r.json
            j["projectorStatus"] = projectorStatus(for: r).rawValue
            if let id = r.mmprojDownloadID, let it = downloader.item(id) { j["projectorDownload"] = ["state": it.state.label, "progress": it.progress] as [String: Any] }
            return j
        }, "totalBytes": totalBytes, "partialBytes": partialBytes,
         "freeBytes": ModelFileStore.freeForImportantUsage(), "importing": isImporting]
    }

    #if DEBUG
    /// Unit/UI-test hook: adds a record without a file check.
    func seedForTests(_ r: ModelRecord) {
        let u = files.root.appendingPathComponent(r.relativePath)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: u.path, contents: Data("GGUF".utf8))
        records.append(r)
    }
    #endif
}

/// Thread-safe cancel flag shared with the copy loop.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
