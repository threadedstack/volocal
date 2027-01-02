import Foundation

private let logger = VLog.logger("idle")

/// The local model as the writer of a note (4.3): the fixed prompt through the model's own template, thinking off, no mood prefill, the lowest
/// temperature, read and written in the build's second place by `LlamaContext.jobWriteStep`. It touches no turn state.
@MainActor
final class LocalNoteWriter: NoteWriter {
    let route = "local"
    private unowned let provider: LocalLlamaProvider
    init(provider: LocalLlamaProvider) { self.provider = provider }

    var modelID: String? { provider.llamaContext == nil ? nil : provider.tokenizerID }
    var calibratedChunk: Int? { provider.background.calibration?.noteChunkTokens }
    func promptCapacity() async -> Int? { await provider.llamaContext?.noteCells }
    private(set) var lastStop: String?

    /// The sampling of a note job: the lowest temperature the settings allow; every other value as the model's default.
    nonisolated static func sampling(maxTokens: Int) -> SamplingParams {
        var p = SamplingParams.voiceDefault
        p.temperature = SamplingParams.ranges["temperature"]?.min ?? 0
        p.maxTokens = maxTokens
        return p
    }

    /// The prompt as the model reads it: system and user message through its template, no tools, thinking off, no `[mood:` prefill, and the
    /// answer begun with the form's first label (`CompactionJob.noteLabel`), so the model continues the note whatever it was trained to reply with.
    func prompt(for request: NoteRequest, begun: String = CompactionJob.noteLabel) -> String {
        provider.template.render([ChatMessage(role: .system, content: request.system), ChatMessage(role: .user, content: request.user)],
                                 addGenerationPrompt: true, thinking: .off, tooling: nil) + begun
    }

    func write(_ request: NoteRequest, stop: IdleStop) async -> NoteWriteResult {
        guard let ctx = provider.llamaContext, !provider.isInactive, !provider.isBackgrounded, !provider.isGenerating else { return .unavailable("no local model ready") }
        provider.attach(stop: stop)
        let first = await generate(ctx, request, begun: CompactionJob.noteLabel, stop: stop)
        guard request.facts, case .written(let out) = first, let begun = CompactionJob.factsPrefill(for: out) else { return first }
        // The note came without its `FACTS:` lines: the answer is continued from the note and the label.
        switch await generate(ctx, request, begun: begun, stop: stop) {
        case .written(let whole): return .written(CompactionJob.factsContinuation(first: out, whole: whole, request: request))
        case .stopped: return .stopped
        default: return first
        }
    }

    /// One generation of the answer from `begun`: the written text begins with it.
    private func generate(_ ctx: LlamaContext, _ request: NoteRequest, begun: String, stop: IdleStop) async -> NoteWriteResult {
        let text = prompt(for: request, begun: begun)
        let addSpecial = provider.template.addSpecial(forRendered: text)
        let params = Self.sampling(maxTokens: request.maxTokens)
        while true {
            if stop.requested { return .stopped }
            let step: NoteStep
            do { step = try await ctx.jobWriteStep(prompt: text, addSpecial: addSpecial, maxTokens: request.maxTokens, sampling: params) }
            catch JobError.noLane { return .unavailable("no proven second place for this model (C01)") }
            catch { return .failed(error.localizedDescription) }
            if step.stopped { lastStop = step.stoppedBy; return .stopped }
            if step.noRoom { return .unavailable("no cells for the note job") }
            if step.complete { return .written(NoteOutput(text: begun + step.text, finished: step.finished, tokens: step.generatedTokens)) }
        }
    }
}

/// The remote model as the writer of a note: a plain request with the same prompt, no streaming, no tools, the lowest temperature. The
/// endpoint's own timeout applies; a failure falls through to the local writer.
@MainActor
final class RemoteNoteWriter: NoteWriter {
    let route = "remote"
    private let config: () -> RemoteServerConfig
    private let thinkingOff: () -> Bool
    private let window: () -> Int
    /// `window`: the remote window in force (the same lookup the always-rules and the budget use).
    init(config: @escaping () -> RemoteServerConfig, thinkingOff: @escaping () -> Bool, window: @escaping () -> Int) {
        self.config = config; self.thinkingOff = thinkingOff; self.window = window
    }
    func promptCapacity() async -> Int? { window() }

    /// A llama.cpp server continues a final assistant message: the answer begins with the form's first label, as the local writer's does.
    nonisolated static func prefillsNote(_ cfg: RemoteServerConfig) -> Bool { cfg.serverType == .llamaCpp }

    /// The request's messages: system and user, then (for a server that continues it) the begun answer.
    nonisolated static func messages(for request: NoteRequest, config cfg: RemoteServerConfig, begun: String = CompactionJob.noteLabel) -> [ChatMessage] {
        var m = [ChatMessage(role: .system, content: request.system), ChatMessage(role: .user, content: request.user)]
        if prefillsNote(cfg) { m.append(ChatMessage(role: .assistant, content: begun)) }
        return m
    }

    var modelID: String? { "remote:" + config().modelName }
    var calibratedChunk: Int? { nil }

    func write(_ request: NoteRequest, stop: IdleStop) async -> NoteWriteResult {
        let cfg = config()
        if let why = RemoteDiagnostics.validate(cfg) { return .unavailable(why) }
        do { try NetworkGate.allow(.remote) } catch { return .unavailable(error.localizedDescription) }
        let first = await generate(request, config: cfg, begun: CompactionJob.noteLabel, stop: stop)
        guard request.facts, case .written(let out) = first, Self.prefillsNote(cfg), let begun = CompactionJob.factsPrefill(for: out) else { return first }
        // The note came without its `FACTS:` lines: the answer is continued from the note and the label.
        switch await generate(request, config: cfg, begun: begun, stop: stop) {
        case .written(let whole): return .written(CompactionJob.factsContinuation(first: out, whole: whole, request: request))
        case .stopped: return .stopped
        default: return first
        }
    }

    /// One request for the answer from `begun`: the written text begins with it when the server continued it.
    private func generate(_ request: NoteRequest, config cfg: RemoteServerConfig, begun: String, stop: IdleStop) async -> NoteWriteResult {
        let params = LocalNoteWriter.sampling(maxTokens: request.maxTokens)
        let messages = Self.messages(for: request, config: cfg, begun: begun)
        let prefilled = Self.prefillsNote(cfg)
        let off = thinkingOff()
        let task = Task.detached { () -> Result<NoteOutput, Error> in
            do { return .success(try await RemoteOpenAIProvider.complete(messages: messages, params: params, config: cfg, thinkingOff: off)) }
            catch { return .failure(error) }
        }
        stop.onRequest { task.cancel() }
        let result = await task.value
        if stop.requested { return .stopped }
        switch result {
        case .success(let o): return .written(prefilled ? NoteOutput(text: begun + o.text, finished: o.finished, tokens: o.tokens) : o)
        case .failure(let e): return .failed(e.localizedDescription)
        }
    }
}

extension RemoteOpenAIProvider {
    /// One whole answer: the text, whether the server ended it (a `finish_reason` other than `length`), and its reported completion tokens. The
    /// reply is read as a stream so the endpoint's own timeout (idle time between packets) means what it does for a turn; nothing of a turn is touched:
    /// its stream, its stats and its read measurements are not used, and no tool is offered.
    nonisolated static func complete(messages: [ChatMessage], params: SamplingParams, config cfg: RemoteServerConfig, thinkingOff: Bool) async throws -> NoteOutput {
        guard let data = completionBody(messages: messages, params: params, config: cfg, thinkingOff: thinkingOff) else { throw RemoteError.badURL("request body") }
        return try await complete(body: data, config: cfg)
    }

    /// The request's JSON. `tools` are offered with the definitions the prompt carries and `callsAllowed` false bans the call (`requestBody`).
    nonisolated static func completionBody(messages: [ChatMessage], params: SamplingParams, config cfg: RemoteServerConfig, thinkingOff: Bool,
                                           tools: [ToolValue] = [], callsAllowed: Bool = true, openerToken: Int? = nil) -> Data? {
        let body = requestBody(messages: messages, params: params, config: cfg, thinkingOff: thinkingOff, tools: tools, callsAllowed: callsAllowed,
                               openerToken: openerToken, includeUsage: true)
        return encode(body, tools: tools)
    }

    nonisolated static func complete(body data: Data, config cfg: RemoteServerConfig) async throws -> NoteOutput {
        guard let url = endpoint(base: cfg.baseURL, path: "chat/completions") else { throw RemoteError.badURL(cfg.baseURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = cfg.timeoutSeconds
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = cfg.timeoutSeconds
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, resp) = try await session.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            var detail = [UInt8]()
            for try await b in bytes { detail.append(b); if detail.count > 4096 { break } }
            throw RemoteError.http(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, detail: errorDetail(detail))
        }
        var text = "", finish: String?, tokens: Int?
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { continue }
            if let err = obj["error"] as? [String: Any] { throw RemoteError.server((err["message"] as? String) ?? "server error") }
            if let u = obj["usage"] as? [String: Any], let c = u["completion_tokens"] as? Int { tokens = c }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
            if let delta = choice["delta"] as? [String: Any], let c = delta["content"] as? String { text += c }
            if let f = choice["finish_reason"] as? String { finish = f }
        }
        guard finish != nil else { throw RemoteError.truncated }
        return NoteOutput(text: text, finished: finish != "length", tokens: tokens)
    }
}
