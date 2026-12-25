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

    /// The sampling of a note job: the lowest temperature the settings allow; every other value as the model's default.
    nonisolated static func sampling(maxTokens: Int) -> SamplingParams {
        var p = SamplingParams.voiceDefault
        p.temperature = SamplingParams.ranges["temperature"]?.min ?? 0
        p.maxTokens = maxTokens
        return p
    }

    /// The prompt as the model reads it: system and user message through its template, no tools, thinking off, no `[mood:` prefill.
    func prompt(for request: NoteRequest) -> String {
        provider.template.render([ChatMessage(role: .system, content: request.system), ChatMessage(role: .user, content: request.user)],
                                 addGenerationPrompt: true, thinking: .off, tooling: nil)
    }

    func write(_ request: NoteRequest, stop: IdleStop) async -> NoteWriteResult {
        guard let ctx = provider.llamaContext, !provider.isInactive, !provider.isBackgrounded, !provider.isGenerating else { return .unavailable("no local model ready") }
        provider.attach(stop: stop)
        let text = prompt(for: request)
        let addSpecial = provider.template.addSpecial(forRendered: text)
        let params = Self.sampling(maxTokens: request.maxTokens)
        while true {
            if stop.requested { return .stopped }
            let step: NoteStep
            do { step = try await ctx.jobWriteStep(prompt: text, addSpecial: addSpecial, maxTokens: request.maxTokens, sampling: params) }
            catch { return .failed(error.localizedDescription) }
            if step.stopped { return .stopped }
            if step.noRoom { return .unavailable("no cells for the note job") }
            if step.complete { return .written(NoteOutput(text: step.text, finished: step.finished, tokens: step.generatedTokens)) }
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
    init(config: @escaping () -> RemoteServerConfig, thinkingOff: @escaping () -> Bool) {
        self.config = config; self.thinkingOff = thinkingOff
    }

    var modelID: String? { "remote:" + config().modelName }
    var calibratedChunk: Int? { nil }

    func write(_ request: NoteRequest, stop: IdleStop) async -> NoteWriteResult {
        let cfg = config()
        if let why = RemoteDiagnostics.validate(cfg) { return .unavailable(why) }
        do { try NetworkGate.allow(.remote) } catch { return .unavailable(error.localizedDescription) }
        let params = LocalNoteWriter.sampling(maxTokens: request.maxTokens)
        let messages = [ChatMessage(role: .system, content: request.system), ChatMessage(role: .user, content: request.user)]
        let off = thinkingOff()
        let task = Task.detached { () -> Result<NoteOutput, Error> in
            do { return .success(try await RemoteOpenAIProvider.complete(messages: messages, params: params, config: cfg, thinkingOff: off)) }
            catch { return .failure(error) }
        }
        stop.onRequest { task.cancel() }
        let result = await task.value
        if stop.requested { return .stopped }
        switch result {
        case .success(let o): return .written(o)
        case .failure(let e): return .failed(e.localizedDescription)
        }
    }
}

extension RemoteOpenAIProvider {
    /// One whole answer (`stream: false`): the text, whether the server ended it (`finish_reason` other than `length`), and its reported
    /// completion tokens. No tool, no mood handling and no request of a turn is touched: a turn's stream, stats and read measurements are not used.
    nonisolated static func complete(messages: [ChatMessage], params: SamplingParams, config cfg: RemoteServerConfig, thinkingOff: Bool) async throws -> NoteOutput {
        guard let url = endpoint(base: cfg.baseURL, path: "chat/completions") else { throw RemoteError.badURL(cfg.baseURL) }
        var body = requestBody(messages: messages, params: params, config: cfg, thinkingOff: thinkingOff, includeUsage: false)
        body["stream"] = false
        guard let data = encode(body, tools: []) else { throw RemoteError.badURL("request body") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = cfg.timeoutSeconds
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = cfg.timeoutSeconds
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw RemoteError.http(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, detail: errorDetail([UInt8](bytes)))
        }
        guard let json = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first, let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String else { throw RemoteError.network("no answer in the reply") }
        let usage = (json["usage"] as? [String: Any])?["completion_tokens"] as? Int
        return NoteOutput(text: content, finished: (choice["finish_reason"] as? String) != "length", tokens: usage)
    }
}
