import Foundation

private let logger = VLog.logger("persona")

enum PersonaError: Error, Equatable, LocalizedError, CustomStringConvertible {
    case emptyName
    case duplicateName(String)
    case notFound(String)
    case builtInUndeletable
    case notBuiltIn
    case invalidOverrides(String)
    /// The prompt is over 25% of n_ctx: nothing is written (`persona.saveBlocked`).
    case saveBlocked(tokens: Int, limit: Int, nCtx: Int)

    /// Stable machine-readable code (harness output, UI test ids).
    var code: String {
        switch self {
        case .saveBlocked: return "persona.saveBlocked"
        case .emptyName: return "persona.emptyName"
        case .duplicateName: return "persona.duplicateName"
        case .notFound: return "persona.notFound"
        case .builtInUndeletable: return "persona.builtInUndeletable"
        case .notBuiltIn: return "persona.notBuiltIn"
        case .invalidOverrides: return "persona.invalidOverrides"
        }
    }
    var description: String {
        switch self {
        case .emptyName: return "\(code): persona name is empty"
        case .duplicateName(let n): return "\(code): a persona named '\(n)' already exists"
        case .notFound(let k): return "\(code): no persona '\(k)'"
        case .builtInUndeletable: return "\(code): the built-in persona cannot be deleted"
        case .notBuiltIn: return "\(code): only a built-in persona can be reset"
        case .invalidOverrides(let r): return "\(code): \(r)"
        case .saveBlocked(let t, let l, let n): return "\(code): prompt is \(t) tokens, limit is \(l) (25% of n_ctx \(n))"
        }
    }
    var errorDescription: String? { description }
}

/// What `applyActive` did (harness `set_persona` output and `state.persona.lastApply`).
struct PersonaApplyReport: Equatable {
    var persona = ""
    var promptTokens = 0
    var personaTruncated = false
    var samplingOverridden = false
    /// none | already | switched | reverted | notDownloaded | wontFit | failed | superseded
    var modelSwitch = "none"
    var model = ""
    var superseded = false
    /// Memory-fit verdict of the model a switch was attempted for (fits|tight|wontFit), "" when no switch.
    var fit = ""

    var json: [String: Any] {
        ["persona": persona, "promptTokens": promptTokens, "personaTruncated": personaTruncated,
         "samplingOverridden": samplingOverridden, "modelSwitch": modelSwitch, "model": model, "superseded": superseded, "fit": fit]
    }
}

/// Saved personas (PocketPal "pals"), persisted to `Application Support/personas.json`. The built-in Default is
/// always present, can be edited and reset but never deleted. Selecting a persona installs the composed prompt
/// (persona text + the composer-owned mood instruction, always last) on the LLM, layers the persona's sampling
/// overrides on the active model's sampling, and switches to the persona's default model when it is on disk.
@MainActor
final class PersonaStore: ObservableObject {
    static let shared = PersonaStore()
    static let currentVersion = 1

    @Published private(set) var personas: [Persona] = []
    /// Model that was loaded before a persona's default model replaced it (restored when that persona is left).
    private(set) var baseModelID: String?
    private(set) var lastApply: PersonaApplyReport?
    private(set) var recoveredFromCorruption = false
    private(set) var lastSaveError: String?

    let fileURL: URL
    let settings: SettingsStore
    weak var llm: LLMManager?
    /// Maps a model id to a file on disk (nil = not downloaded). Replaced by D06's catalog.
    var modelResolver: (String) -> String? = PersonaStore.resolveModelOnDisk
    private var applySeq = 0
    /// True from the moment a persona is chosen until its apply (model swap, prompt, sampling) has finished.
    /// Readiness (`wait_ready`) waits on it so a persona-driven model swap is never invisible.
    private(set) var applyPending = false

    nonisolated static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("personas.json")
    }

    init(fileURL: URL = PersonaStore.defaultFileURL, settings: SettingsStore = .shared) {
        self.fileURL = fileURL
        self.settings = settings
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
    }

    /// Unit/UI-test hook: adds a persona without the limit check or an LLM.
    func seedForTests(_ p: Persona) { personas.append(p) }

    // MARK: Lookup

    var defaultPersona: Persona { personas.first { $0.id == Persona.defaultID } ?? Persona.builtInDefault }
    var activePersona: Persona {
        personas.first { $0.id.uuidString == settings.activePersonaID } ?? defaultPersona
    }
    func persona(id: UUID) -> Persona? { personas.first { $0.id == id } }
    func persona(named name: String) -> Persona? {
        personas.first { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }
    /// Resolves a harness/UI key: a UUID string or a name.
    func resolve(_ key: String) throws -> Persona {
        if let u = UUID(uuidString: key), let p = persona(id: u) { return p }
        if let p = persona(named: key) { return p }
        throw PersonaError.notFound(key)
    }

    // MARK: Limits

    /// n_ctx the next prompt will run against: the loaded context, else the configured one.
    var contextTokens: Int {
        if let c = llm?.local.context { return c.contextSize }
        return llm?.local.contextTokens ?? ModelFit.plannedContext(forModelID: SettingsStore.shared.activeModelID)
    }
    var tokenLimit: Int { PromptComposer.personaTokenLimit(nCtx: contextTokens) }

    /// Token count with the loaded tokenizer; without a model a conservative 1 token per 3 characters.
    func countTokens(_ text: String) async -> Int {
        if let c = llm?.local.context { return c.tokenCountNow(text) }   // never queued behind a running generation
        return (text.count + 2) / 3
    }

    private func checkPrompt(_ prompt: String) async throws {
        let sanitized = PromptComposer.sanitizePersona(prompt)
        let tokens = await countTokens(sanitized)
        let limit = tokenLimit
        if tokens > limit {
            logger.warning("[persona] save blocked tokens=\(tokens) limit=\(limit) n_ctx=\(contextTokens)")
            throw PersonaError.saveBlocked(tokens: tokens, limit: limit, nCtx: contextTokens)
        }
    }

    private func checkName(_ name: String, except id: UUID?) throws -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { throw PersonaError.emptyName }
        if let other = persona(named: n), other.id != id { throw PersonaError.duplicateName(n) }
        return n
    }

    // MARK: CRUD

    @discardableResult
    func create(name: String, prompt: String, defaultModelID: String? = nil, samplingOverrides: SamplingOverrides? = nil) async throws -> Persona {
        let n = try checkName(name, except: nil)
        try await checkPrompt(prompt)
        let p = Persona(name: n, systemPrompt: prompt, defaultModelID: Self.clean(defaultModelID),
                        samplingOverrides: Self.clean(samplingOverrides))
        personas.append(p)
        save()
        logger.info("[persona] create id=\(p.id.uuidString) name=\(p.name) chars=\(prompt.count)")
        return p
    }

    /// Updates the given fields (nil = unchanged). Pass `clearModel`/`clearOverrides` to remove those. If the
    /// edited persona is active its prompt, sampling and model are re-applied.
    @discardableResult
    func update(id: UUID, name: String? = nil, prompt: String? = nil, defaultModelID: String?? = nil,
                samplingOverrides: SamplingOverrides?? = nil) async throws -> Persona {
        guard var p = persona(id: id) else { throw PersonaError.notFound(id.uuidString) }
        if let name { p.name = try checkName(name, except: id) }
        if let prompt { try await checkPrompt(prompt); p.systemPrompt = prompt }
        if let m = defaultModelID { p.defaultModelID = Self.clean(m) }
        if let o = samplingOverrides { p.samplingOverrides = Self.clean(o) }
        replace(p)
        logger.info("[persona] update id=\(p.id.uuidString) name=\(p.name)")
        if p.id == activePersona.id { _ = await applyActive() }
        return p
    }

    @discardableResult
    func duplicate(id: UUID) async throws -> Persona {
        guard let src = persona(id: id) else { throw PersonaError.notFound(id.uuidString) }
        var name = "\(src.name) copy", n = 2
        while persona(named: name) != nil { name = "\(src.name) copy \(n)"; n += 1 }
        let p = Persona(name: name, systemPrompt: src.systemPrompt, defaultModelID: src.defaultModelID, samplingOverrides: src.samplingOverrides)
        personas.append(p)
        save()
        logger.info("[persona] duplicate from=\(src.name) id=\(p.id.uuidString) name=\(p.name)")
        return p
    }

    /// Deletes a user persona. Deleting the active one falls back to Default (and re-applies it).
    func delete(id: UUID) async throws {
        guard let p = persona(id: id) else { throw PersonaError.notFound(id.uuidString) }
        guard !p.isBuiltIn else { throw PersonaError.builtInUndeletable }
        let wasActive = p.id == activePersona.id
        personas.removeAll { $0.id == id }
        save()
        logger.info("[persona] delete id=\(id.uuidString) name=\(p.name) wasActive=\(wasActive)")
        if wasActive {
            settings.activePersonaID = Persona.defaultID.uuidString
            _ = await applyActive()
        }
    }

    /// Restores a built-in's shipped prompt (and clears its model/sampling overrides).
    @discardableResult
    func resetBuiltIn(id: UUID) async throws -> Persona {
        guard var p = persona(id: id) else { throw PersonaError.notFound(id.uuidString) }
        guard p.isBuiltIn, let original = p.originalPrompt else { throw PersonaError.notBuiltIn }
        p.systemPrompt = original
        p.defaultModelID = nil
        p.samplingOverrides = nil
        replace(p)
        logger.info("[persona] reset id=\(id.uuidString) name=\(p.name)")
        if p.id == activePersona.id { _ = await applyActive() }
        return p
    }

    @discardableResult
    func select(id: UUID) async throws -> PersonaApplyReport {
        guard persona(id: id) != nil else { throw PersonaError.notFound(id.uuidString) }
        beginSelect(id: id)
        logger.info("[persona] select id=\(id.uuidString) name=\(activePersona.name)")
        return await applyActive()
    }

    /// Synchronous half of `select`: makes `id` active and marks the apply pending. UI callers run this before
    /// spawning the async apply so readiness already reports busy when the tap returns.
    func beginSelect(id: UUID) {
        settings.activePersonaID = id.uuidString
        applyPending = true
    }

    private func replace(_ p: Persona) {
        if let i = personas.firstIndex(where: { $0.id == p.id }) { personas[i] = p }
        save()
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
    private static func clean(_ o: SamplingOverrides?) -> SamplingOverrides? { (o?.isEmpty ?? true) ? nil : o }

    // MARK: Applying

    /// Installs the active persona on the LLM: model first (when it differs and is on disk), then the composed
    /// prompt (fitted to 25% of the NEW n_ctx), then the sampling.
    @discardableResult
    func applyActive(switchModel doSwitch: Bool = true) async -> PersonaApplyReport {
        applySeq += 1
        let seq = applySeq
        applyPending = true
        NotificationCenter.default.post(name: .conversationSetupChanged, object: nil)
        defer { if seq == applySeq { applyPending = false } }
        let p = activePersona
        var report = PersonaApplyReport(persona: p.name)
        guard let llm else {
            lastApply = report
            return report
        }
        if doSwitch { await switchModel(for: p, llm: llm, report: &report) }
        guard seq == applySeq else { report.superseded = true; return report }

        let params = ["persona": p.name, "date": ISO8601DateFormatter().string(from: Date()).prefix(10).description]
        if let ctx = llm.local.context {
            let fit = await PromptComposer.composeFitted(personaName: p.name, persona: p.systemPrompt, params: params,
                                                         nCtx: ctx.contextSize) { await ctx.tokenCount($0) }
            llm.applyPrompt(fit.composed)
            report.promptTokens = fit.personaTokens
            report.personaTruncated = fit.truncated
        } else {
            llm.applyPrompt(PromptComposer.compose(personaName: p.name, persona: p.systemPrompt, params: params))
            report.promptTokens = await countTokens(llm.composed.persona)
        }

        let stored = settings.sampling(forModelID: settings.activeModelID)
        let overrides = p.samplingOverrides
        if let o = overrides, !o.isEmpty {
            let base = stored ?? llm.local.modelDefaultSampling
            llm.local.setSampling(o.apply(to: base), userSet: true)
            report.samplingOverridden = true
        } else if let stored {
            llm.local.setSampling(stored, userSet: true)
        } else {
            llm.local.resetSamplingToModelDefaults()
        }
        logger.info("[persona] applied name=\(p.name) tokens=\(report.promptTokens) truncated=\(report.personaTruncated) overrides=\(report.samplingOverridden) model=\(report.modelSwitch)")
        lastApply = report
        return report
    }

    private func switchModel(for p: Persona, llm: LLMManager, report: inout PersonaApplyReport) async {
        let loaded = llm.effectiveModelID
        func same(_ a: String, _ b: String?) -> Bool { b != nil && (a as NSString).lastPathComponent == (b! as NSString).lastPathComponent }
        let target: String
        let reverting: Bool
        if let want = p.defaultModelID {
            target = want; reverting = false
            if same(want, loaded) { report.modelSwitch = "already"; report.model = want; return }
        } else if let base = baseModelID {
            target = base; reverting = true
            if same(base, loaded) { baseModelID = nil; save(); report.modelSwitch = "already"; report.model = base; return }
        } else { return }
        let resolution = ModelResolver.resolve(target)
        guard let path = modelResolver(resolution.id) else {
            logger.warning("[persona] default model not downloaded id=\(target) persona=\(p.name)")
            report.modelSwitch = "notDownloaded"; report.model = target
            return
        }
        // Memory-fit gate: a model that cannot fit next to STT+TTS is never loaded (the resident model stays).
        let fit = ModelFit.classify(resolution, residentLLMBytes: llm.modelSizeBytes)
        report.fit = fit.fit.rawValue
        if fit.fit == .wontFit {
            logger.warning("[persona] model wontFit id=\(target) need_mb=\(fit.needMB) headroom_mb=\(fit.headroomMB)")
            report.modelSwitch = "wontFit"; report.model = target
            return
        }
        let previous = loaded
        if !reverting && baseModelID == nil { baseModelID = [loaded, settings.activeModelID].compactMap { $0 }.first { !$0.isEmpty }; save() }
        logger.info("[persona] model_switch from=\(previous ?? "none") to=\(target) reverting=\(reverting)")
        do {
            try await llm.swapModel(path: path)
            settings.activeModelID = target
            if llm.isModelLoaded { settings.lastGoodModelID = target }   // a load skipped in perception mode proved nothing
            if reverting { baseModelID = nil }
            save()
            report.modelSwitch = reverting ? "reverted" : "switched"
            report.model = target
        } catch is CancellationError {
            // A newer load/unload took over (last request wins): it owns the model now. Reloading the previous
            // model here would supersede THAT load and ping-pong between the two requests.
            logger.info("[persona] model_switch to=\(target) superseded by a newer load")
            report.modelSwitch = "superseded"; report.model = target; report.superseded = true
        } catch {
            logger.error("[persona] model_switch failed to=\(target): \(error.localizedDescription)")
            report.modelSwitch = "failed"; report.model = target
            if let previous, let old = modelResolver(previous) { try? await llm.swapModel(path: old) }
            if !reverting { baseModelID = nil; save() }
        }
    }

    /// Default resolver: the models directory, then its `dev/` folder (dev-fetched GGUFs), by file name.
    nonisolated static func resolveModelOnDisk(_ id: String) -> String? {
        let fm = FileManager.default
        if id.hasPrefix("/") { return fm.fileExists(atPath: id) ? id : nil }
        if let p = ModelFileStore.shared.locate(file: id), id.hasSuffix(".gguf") { return p }
        let dir = ModelRegistry.modelsDirectory
        for c in [dir.appendingPathComponent(id), dir.appendingPathComponent("dev").appendingPathComponent(id),
                  dir.appendingPathComponent("dev").appendingPathComponent((id as NSString).lastPathComponent)] {
            if let a = try? fm.attributesOfItem(atPath: c.path), (a[.size] as? UInt64 ?? 0) > 1024 { return c.path }
        }
        return nil
    }

    // MARK: Persistence

    private struct Document: Codable {
        var version = PersonaStore.currentVersion
        var personas: [Persona] = []
        var baseModelID: String?

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
            // Entry by entry: one malformed persona never discards the others.
            personas = ((try? c.decodeIfPresent([Lossy<Persona>].self, forKey: .personas)) ?? nil)?.compactMap(\.value) ?? []
            baseModelID = ((try? c.decodeIfPresent(String.self, forKey: .baseModelID)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
        }
        private enum K: String, CodingKey { case version, personas, baseModelID }
    }
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    private func load() {
        var doc = Document()
        var fileMissing = true
        if let data = try? Data(contentsOf: fileURL) {
            fileMissing = false
            if let d = try? JSONDecoder().decode(Document.self, from: data) { doc = d } else {
                recoveredFromCorruption = true
                let aside = fileURL.deletingLastPathComponent().appendingPathComponent("personas.corrupt.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: fileURL, to: aside)
                logger.error("[persona] corrupt file moved aside path=\(aside.lastPathComponent)")
            }
        }
        var list = doc.personas
        var seen = Set<UUID>()
        list = list.filter { seen.insert($0.id).inserted }
        let shipped = Persona.builtInDefault
        if let i = list.firstIndex(where: { $0.id == Persona.defaultID }) {
            // Keep the user's edits; adopt a changed shipped text only when the stored prompt was never edited.
            var d = list[i]
            d.isBuiltIn = true
            if d.systemPrompt == d.originalPrompt { d.systemPrompt = shipped.systemPrompt }
            d.originalPrompt = shipped.originalPrompt
            list[i] = d
        } else {
            list.insert(shipped, at: 0)   // seeded (first launch) or restored (the file lost it)
        }
        personas = list
        baseModelID = doc.baseModelID
        if persona(id: UUID(uuidString: settings.activePersonaID) ?? UUID()) == nil, !settings.activePersonaID.isEmpty {
            logger.warning("[persona] active id \(settings.activePersonaID) is gone, using Default")
        }
        if fileMissing || recoveredFromCorruption { save() }
        logger.info("[persona] loaded count=\(personas.count) active=\(activePersona.name)")
    }

    func save() {
        var doc = Document()
        doc.personas = personas
        doc.baseModelID = baseModelID
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(doc).write(to: fileURL, options: [.atomic])
            lastSaveError = nil
        } catch {
            lastSaveError = "\(error)"
            logger.error("[persona] save failed \(error)")
        }
    }

    // MARK: State

    func stateJSON() -> [String: Any] {
        ["active": activePersona.name, "activeID": activePersona.id.uuidString, "count": personas.count,
         "names": personas.map(\.name), "personas": personas.map(\.json), "tokenLimit": tokenLimit, "nCtx": contextTokens,
         "baseModelID": baseModelID ?? NSNull(), "lastApply": lastApply?.json ?? NSNull(),
         "recoveredFromCorruption": recoveredFromCorruption, "file": fileURL.lastPathComponent]
    }
}
