import Foundation

private let logger = VLog.logger("dl")

/// D03: where downloaded models live and how they are found. Layout (relative to `Documents/models`, the only form
/// ever stored, because the container UUID can change): `hf/<author>/<repo>/<file>` plus `<file>.part` and
/// `<file>.part.json` (etag + expected size for `If-Range`) while a download is in flight. The whole tree is excluded
/// from backup.
struct ModelFileStore: Sendable {
    let root: URL

    init(root: URL = ModelRegistry.modelsDirectory) { self.root = root }

    static let shared = ModelFileStore()

    // MARK: Paths

    /// Segments of `author/repo/path/to/file.gguf` must be plain names: no traversal, no empty or hidden components.
    static func validSegments(repo: String, file: String) -> Bool {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.+()")
        let repoParts = repo.split(separator: "/", omittingEmptySubsequences: false)
        let fileParts = file.split(separator: "/", omittingEmptySubsequences: false)
        guard repoParts.count == 2, !fileParts.isEmpty, file.lowercased().hasSuffix(".gguf") else { return false }
        return (repoParts + fileParts).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && $0.unicodeScalars.allSatisfy(ok.contains) }
    }

    func relativePath(repo: String, file: String) -> String { "hf/\(repo)/\(file)" }
    func finalURL(repo: String, file: String) -> URL { root.appendingPathComponent(relativePath(repo: repo, file: file)) }
    func partURL(repo: String, file: String) -> URL { URL(fileURLWithPath: finalURL(repo: repo, file: file).path + ".part") }
    func metaURL(repo: String, file: String) -> URL { URL(fileURLWithPath: finalURL(repo: repo, file: file).path + ".part.json") }

    // MARK: Knowledge pack files (their own directory, never scanned as a model)

    /// Where pack files (`<id>.vkp`) are downloaded to and wait for their install.
    var packsDirectory: URL { root.appendingPathComponent("packs", isDirectory: true) }

    /// A pack file name is `<id>.vkp`: lower-case letters, digits and hyphens, so a catalog entry cannot name a path.
    static func validPackFile(_ file: String) -> Bool {
        guard file.hasSuffix(".vkp") else { return false }
        let id = file.dropLast(4)
        return !id.isEmpty && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// True when `spec` names files this store may create: a model by `validSegments`, a pack by `validPackFile`.
    func isValid(_ spec: DownloadSpec) -> Bool {
        spec.isPack ? Self.validPackFile(spec.file) : Self.validSegments(repo: spec.repo, file: spec.file)
    }
    func relativePath(_ spec: DownloadSpec) -> String { spec.isPack ? "packs/\(spec.file)" : relativePath(repo: spec.repo, file: spec.file) }
    func finalURL(_ spec: DownloadSpec) -> URL { root.appendingPathComponent(relativePath(spec)) }
    func partURL(_ spec: DownloadSpec) -> URL { URL(fileURLWithPath: finalURL(spec).path + ".part") }
    func metaURL(_ spec: DownloadSpec) -> URL { URL(fileURLWithPath: finalURL(spec).path + ".part.json") }
    var queueURL: URL { root.appendingPathComponent("downloads.json") }

    func size(of url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func prepareDirectory(for url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        Self.excludeFromBackup(root)
        Self.excludeFromBackup(root.appendingPathComponent("hf"))
        Self.excludeFromBackup(packsDirectory)
    }

    static func excludeFromBackup(_ url: URL) {
        var u = url
        var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? u.setResourceValues(v)
    }

    // MARK: Lookup

    /// A finished model by file name: `hf/<author>/<repo>/<file>` first (any author/repo), then the legacy flat
    /// `models/<file>`. Returns nil for stubs (<= 1 KB).
    func locate(file: String) -> String? {
        let fm = FileManager.default
        let name = (file as NSString).lastPathComponent
        let hf = root.appendingPathComponent("hf")
        if let authors = try? fm.contentsOfDirectory(atPath: hf.path) {
            for a in authors.sorted() {
                let ad = hf.appendingPathComponent(a)
                for r in ((try? fm.contentsOfDirectory(atPath: ad.path)) ?? []).sorted() {
                    let p = ad.appendingPathComponent(r).appendingPathComponent(name)
                    if size(of: p) > 1024 { return p.path }
                }
            }
        }
        let local = root.appendingPathComponent("local").appendingPathComponent(name)
        if size(of: local) > 1024 { return local.path }
        let legacy = root.appendingPathComponent(name)
        return size(of: legacy) > 1024 ? legacy.path : nil
    }

    struct Entry: Equatable, Sendable {
        var relativePath: String
        var bytes: Int64
        var isPartial: Bool
    }

    /// Every GGUF (and `.part`) under `hf/` and `local/` (D04 imports), plus legacy flat GGUFs, with root-relative paths.
    func scan() -> [Entry] {
        let fm = FileManager.default
        var out: [Entry] = []
        let rootPath = root.resolvingSymlinksInPath().path
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        func add(_ url: URL) {
            let p = url.resolvingSymlinksInPath().path
            guard p.hasPrefix(base) else { return }
            let rel = String(p.dropFirst(base.count))
            let isPart = rel.hasSuffix(".part")
            guard isPart || rel.lowercased().hasSuffix(".gguf") else { return }
            out.append(Entry(relativePath: rel, bytes: size(of: url), isPartial: isPart))
        }
        for sub in ["hf", "local"] {
            if let e = fm.enumerator(at: root.appendingPathComponent(sub), includingPropertiesForKeys: nil) {
                for case let u as URL in e { add(u) }
            }
        }
        for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where n.lowercased().hasSuffix(".gguf") {
            add(root.appendingPathComponent(n))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: Migration

    /// Moves a legacy flat `models/<file>` (the original default model) to its `hf/<repo>/<file>` home, same volume, so it is
    /// never re-downloaded. Returns true when a file moved.
    @discardableResult
    func migrateLegacy(repo: String, file: String) -> Bool {
        let fm = FileManager.default
        let legacy = root.appendingPathComponent(file)
        let dest = finalURL(repo: repo, file: file)
        guard Self.validSegments(repo: repo, file: file), size(of: legacy) > 1024 else { return false }
        if fm.fileExists(atPath: dest.path) {
            // A build without D03 re-downloaded the flat file next to the migrated one: drop the duplicate.
            if size(of: dest) == size(of: legacy) {
                try? fm.removeItem(at: legacy)
                logger.info("migrate: removed duplicate flat \(file) (hf copy is identical in size)")
            }
            return false
        }
        do {
            try prepareDirectory(for: dest)
            try fm.moveItem(at: legacy, to: dest)
            Self.excludeFromBackup(dest)
            logger.info("migrate \(file) -> \(relativePath(repo: repo, file: file)) bytes=\(size(of: dest))")
            return true
        } catch {
            logger.error("migrate failed \(file): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Free space

    /// Preflight figure (counts purgeable space the system will reclaim).
    static func freeForImportantUsage() -> Int64 {
        let v = try? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// What the volume can really still write (no purgeable space): the figure the write loop's reserve stop uses.
    static func freeRaw() -> Int64 {
        let v = try? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(v?.volumeAvailableCapacity ?? 0)
    }
}
