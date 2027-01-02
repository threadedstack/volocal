import Foundation

private let logger = VLog.logger("llm.remote")

/// Why a remote request failed. `reason` is the label the router logs as `[route] fallback reason=` (R02).
enum RemoteError: Error, Equatable, LocalizedError {
    case badURL(String)
    case unauthorized(String)
    case http(status: Int, detail: String)
    case network(String)
    case timeout
    /// The connection ended without `[DONE]` or a `finish_reason`: a half reply must never count as complete.
    case truncated
    /// The server sent an `error` object inside the stream.
    case server(String)

    var reason: String {
        switch self {
        case .badURL: return "badurl"
        case .unauthorized: return "http4xx"
        case .http(let s, _): return (400..<500).contains(s) ? "http4xx" : "http5xx"
        case .network: return "network"
        case .timeout: return "timeout"
        case .truncated: return "truncated"
        case .server: return "server"
        }
    }

    var errorDescription: String? {
        switch self {
        case .badURL(let u): return "Invalid remote URL: \(u)"
        case .unauthorized(let d): return "Remote server rejected the API key (401)\(d.isEmpty ? "" : ": \(d)")"
        case .http(let s, let d): return "Remote server error \(s)\(d.isEmpty ? "" : ": \(d)")"
        case .network(let d): return "Remote server unreachable: \(d)"
        case .timeout: return "Remote server timed out"
        case .truncated: return "Remote reply was cut off"
        case .server(let d): return "Remote server error: \(d)"
        }
    }
}

/// Mid-stream gap reports (R3-13): the router starts a local continuation prefill on `.suspected` and switches
/// emission on `.confirmed`.
enum RemoteStall: Equatable, Sendable {
    /// No content for `RemoteOpenAIProvider.stallGap`.
    case suspected
    /// Content arrived again after a `.suspected`.
    case recovered
    /// Still silent `confirmAfter` after `.suspected`.
    case confirmed
}

/// Facts about the most recent remote request (harness `state.llm.remote`, tests).
struct RemoteTurnStats: Equatable, Sendable {
    var connectMs = 0
    var ttftMs = 0
    var tokens = 0
    var reasoningDeltas = 0
    var outcome = ""
    var maxGapMs = 0
    /// What the server says it read for this prompt (llama.cpp `timings.prompt_n` / `prompt_ms`): tokens it processed, which leaves
    /// out a prefix it had cached, and the time that took. Zero when the server reports none.
    var promptTokens = 0
    var promptMs = 0.0
    /// The server's reported token counts for this request, when it sent them.
    var usage: RemoteUsage?
}

/// `LLMBackend` for any OpenAI-compatible chat server (llama.cpp `llama-server`, Ollama, LM Studio, OpenAI...).
/// POSTs `{base}/chat/completions` with `stream: true` and turns the SSE reply into `LLMEvent`s.
@MainActor
final class RemoteOpenAIProvider: LLMBackend, RoutableRemote {
    nonisolated var backendID: String { "remote" }

    /// Inter-token gap that counts as a stall once the first content arrived (R3-13), and how much longer it
    /// must last to be confirmed.
    nonisolated static let stallGap: TimeInterval = 1.5
    nonisolated static let confirmAfter: TimeInterval = 1.0

    private let config: () -> RemoteServerConfig
    private let systemPrompt: () -> String
    /// The system text in its parts (persona, the user's rules block, mood instruction) when the rules sit between the other two; the
    /// tool lead rewrites the persona and the instruction as it always has and the rules are put in after, as the user wrote them.
    private let systemParts: (() -> (persona: String, rules: String, suffix: String))?
    private let thinkingOff: () -> Bool
    /// Called on the MainActor for stall transitions of the reply in flight.
    var onStall: ((RemoteStall) -> Void)?

    private(set) var lastStats = RemoteTurnStats()
    private(set) var requestCount = 0
    /// Content deltas received so far by the reply in flight (0 when idle) and whether one is in flight.
    private(set) var liveTokens = 0
    var isStreaming: Bool { activeTask != nil }
    private var activeTask: Task<Void, Never>?
    private var activeSession: URLSession?
    private var seq: UInt64 = 0

    init(config: @escaping () -> RemoteServerConfig, systemPrompt: @escaping () -> String,
         systemParts: (() -> (persona: String, rules: String, suffix: String))? = nil, thinkingOff: @escaping () -> Bool = { true }) {
        self.config = config
        self.systemPrompt = systemPrompt
        self.systemParts = systemParts
        self.thinkingOff = thinkingOff
    }

    var isReady: Bool { Self.endpoint(base: config().baseURL, path: "chat/completions") != nil }

    // MARK: URL + request building

    /// `http://host:8080` and `http://host:8080/v1/` both mean `http://host:8080/v1`; a base that already has a
    /// path (e.g. `https://openrouter.ai/api/v1`) is kept as given.
    nonisolated static func normalizeBase(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), ["http", "https"].contains(scheme),
              u.host?.isEmpty == false else { return nil }
        if u.path.isEmpty { s += "/v1" }
        return s
    }

    nonisolated static func endpoint(base: String, path: String) -> URL? {
        normalizeBase(base).flatMap { URL(string: $0 + "/" + path) }
    }

    static let format = OpenAIToolFormat()

    /// The request as bytes. `tools` is written from the ordered values (parameter order is meaningful to the
    /// model and the server's template), everything else with sorted keys.
    nonisolated static func encode(_ body: [String: Any], tools: [ToolValue]) -> Data? {
        var b = body
        b.removeValue(forKey: "tools")
        guard var data = try? JSONSerialization.data(withJSONObject: b, options: [.sortedKeys]) else { return nil }
        if !tools.isEmpty, data.last == UInt8(ascii: "}") {
            data.removeLast()
            let list = "," + OpenAIToolFormat.quote("tools") + ":" + OpenAIToolFormat.json(.array(tools)) + "}"
            data.append(Data(list.utf8))
        }
        return data
    }

    /// The JSON body of one chat request. llama.cpp-only fields go out only for `serverType == .llamaCpp`.
    /// `callsAllowed` false: the pass after the last tool round. The tools stay in the prompt and the reply is the spoken one: a
    /// llama.cpp server gets the call opener's token banned (`openerToken`, as the local sampler bans it), any other `tool_choice: none`.
    nonisolated static func requestBody(messages: [ChatMessage], params: SamplingParams, config: RemoteServerConfig, thinkingOff: Bool,
                            tools: [ToolValue] = [], callsAllowed: Bool = true, openerToken: Int? = nil, includeUsage: Bool = true) -> [String: Any] {
        let p = params.clamped()
        var body: [String: Any] = [
            "model": config.modelName,
            "messages": messages.map { wireMessage($0) },
            "stream": true,
            "temperature": p.temperature,
            "top_p": p.topP,
            "max_tokens": p.maxTokens,
        ]
        // The server then ends the stream with a chunk of its own token counts (`usage`): the request is not otherwise changed to get it.
        // A server that rejects the field is asked without it (`usageRefused`).
        if includeUsage { body["stream_options"] = ["include_usage": true] }
        if !tools.isEmpty {
            body["tools"] = tools.map { OpenAIToolFormat.foundation($0) }
            body["parallel_tool_calls"] = true
            if !callsAllowed {
                if config.serverType != .llamaCpp { body["tool_choice"] = "none" }
                else if let openerToken { body["logit_bias"] = [[openerToken, false] as [Any]] }
            }
        }
        if !p.stop.isEmpty { body["stop"] = p.stop }
        if p.seed >= 0 { body["seed"] = p.seed }
        if config.serverType == .llamaCpp {
            body["top_k"] = p.topK
            body["min_p"] = p.minP
            body["repeat_penalty"] = p.penaltyRepeat
            if thinkingOff { body["chat_template_kwargs"] = ["enable_thinking": false] }
        }
        return body
    }

    /// One message as OpenAI JSON. Text-only stays a plain string; a message with images becomes content parts,
    /// the text first and then each image as a base64 JPEG data URL, in order (spec 4H).
    nonisolated static func wireMessage(_ m: ChatMessage) -> [String: Any] {
        if m.role == .tool {
            return ["role": "tool", "tool_call_id": m.toolCallID ?? "", "content": m.content]
        }
        if m.role == .assistant, !m.toolCalls.isEmpty {
            let calls: [[String: Any]] = m.toolCalls.map { c in
                ["id": c.id, "type": "function", "function": ["name": c.name, "arguments": OpenAIToolFormat.argumentsJSON(c)]]
            }
            return ["role": "assistant", "content": m.content, "tool_calls": calls]
        }
        let urls = m.images.compactMap { $0.jpegDataURL() }
        guard !urls.isEmpty else { return ["role": m.role.rawValue, "content": m.content] }
        func image(_ u: String) -> [String: Any] { ["type": "image_url", "image_url": ["url": u]] }
        func text(_ t: String) -> [String: Any] { ["type": "text", "text": t] }
        let frames = min(m.frameCount, urls.count)
        // Camera frames: the hint, the frames oldest first, then the user's words, as the on-device prompt has them.
        guard frames > 0 else { return ["role": m.role.rawValue, "content": [text(m.content)] + urls.map(image)] }
        var parts: [[String: Any]] = urls.dropLast(frames).map(image)
        parts.append(text(ChatTemplates.frameHintText))
        parts += urls.suffix(frames).map(image)
        if !m.content.isEmpty { parts.append(text(m.content)) }
        return ["role": m.role.rawValue, "content": parts]
    }

    /// The conversation as sent: our composed system prompt (persona + mood instruction) first unless the
    /// caller already supplied one.
    /// `tools`: the tools offered with this request. The system text is composed exactly as the local prompt is for them
    /// (`PromptComposer.suffix`), so a server renders the same system turn as the on-device model.
    func wireMessages(_ messages: [ChatMessage], tools: [ToolSpec] = []) -> [ChatMessage] {
        // Result images ride on a user message; then only the newest image set stays.
        let messages = ImageHistory.collapseOlder(Self.format.place(messages))   // only the newest image set is sent as images, same as the local model
        if messages.first?.role == .system { return messages }
        let specs = tools.map(\.forLocal)
        var system = PromptComposer.suffix(systemPrompt(), tools: specs)
        if let parts = systemParts?() {
            system = PromptComposer.suffix(parts.persona, tools: specs) + (parts.rules.isEmpty ? "" : PromptComposer.separator + parts.rules) + PromptComposer.suffix(parts.suffix, tools: specs)
        }
        return [ChatMessage(role: .system, content: system)] + messages
    }

    #if DEBUG
    /// Harness `last_remote_body`: the JSON of the newest request, as sent.
    var debugLastRequestBody: Data?
    /// Harness `last_remote_body {decision: true}`: the JSON of the newest decision request (`decide`).
    var debugLastDecisionBody: Data?
    /// Harness: the requests sent, in order (`decision` or `turn`).
    private(set) var debugRequestOrder: [String] = []
    #endif
    /// The server's token counts of the decision's fixed texts, by endpoint and model.
    fileprivate var decisionBounds: [String: Int] = [:]

    /// The definitions every request carries, as the on-device prompt does on every pass (the pass that follows a tool result offers no
    /// call, but the prompt still holds the tools): sent when a request offers none.
    var promptTools: [ToolSpec] = []

    /// Cuts the conversation of a request to the remote window (`LLMManager.cutForRemote`); nil sends it whole.
    var cutHistory: (([ChatMessage]) async -> [ChatMessage])?

    // MARK: The call opener's token (llama.cpp)

    /// A llama.cpp server's own endpoints (`/props`, `/tokenize`) sit beside `/v1`, not under it.
    nonisolated static func serverRoot(base: String) -> String? {
        guard var s = normalizeBase(base) else { return nil }
        if s.hasSuffix("/v1") { s.removeLast(3) }
        return s
    }

    /// The one token that opens a tool call in the server model's own format: its template (`/props`) names the format as a
    /// local model's does (`ToolFormatResolver`), its tokenizer (`/tokenize`) gives the opener. nil when the template names no
    /// format or the opener is not one token (banning the first token of a longer one would block ordinary text).
    nonisolated static func openerToken(config cfg: RemoteServerConfig, timeout: TimeInterval) async throws -> Int? {
        guard let root = serverRoot(base: cfg.baseURL), let props = URL(string: root + "/props"), let tokenize = URL(string: root + "/tokenize") else {
            throw RemoteError.badURL(cfg.baseURL)
        }
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        func answer(_ request: URLRequest) async throws -> [String: Any] {
            var req = request
            if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RemoteError.http(status: status, detail: req.url?.path ?? "")
            }
            return object
        }
        let template = try await answer(URLRequest(url: props))["chat_template"] as? String
        let choice = ToolFormatResolver.choose(templateText: template, arch: nil)
        guard choice.source == "template", let format = ToolFormatResolver.format(id: choice.id, templateText: template, conversationStart: Date()) else { return nil }
        var req = URLRequest(url: tokenize)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["content": format.callOpener, "parse_special": true])
        let tokens = try await answer(req)["tokens"] as? [Int] ?? []
        return tokens.count == 1 ? tokens[0] : nil
    }

    /// The servers already asked, by base URL and model. A lookup that failed is not kept: the next such pass asks again.
    /// Endpoints (`measurementKey`) whose server answered 400/422 to `stream_options`: later requests to them go without the field.
    private var usageRefused: Set<String> = []
    private var openerTokens: [String: Int?] = [:]

    private func openerToken(_ cfg: RemoteServerConfig, timeout: TimeInterval) async -> Int? {
        let key = cfg.baseURL + "|" + cfg.modelName
        if let known = openerTokens[key] { return known }
        do {
            let token = try await Self.openerToken(config: cfg, timeout: timeout)
            openerTokens.updateValue(token, forKey: key)
            logger.info("[llm.remote] call opener token=\(token.map(String.init) ?? "none")")
            return token
        } catch {
            logger.warning("[llm.remote] call opener lookup failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: Streaming

    /// Idle timeout per packet (seconds); tests shorten it.
    var requestTimeout: TimeInterval = 30

    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        cancelActive(log: false)
        seq += 1
        requestCount += 1
        #if DEBUG
        debugRequestOrder.append("turn")
        #endif
        liveTokens = 0
        let mySeq = seq
        let cfg = config()
        RemoteWindowLookup.retryIfUnreported(cfg)
        return AsyncThrowingStream { continuation in
            guard let url = Self.endpoint(base: cfg.baseURL, path: "chat/completions") else {
                lastStats = RemoteTurnStats(outcome: "badurl")
                continuation.finish(throwing: RemoteError.badURL(cfg.baseURL))
                return
            }
            do { try NetworkGate.allow(.remote) } catch {
                lastStats = RemoteTurnStats(outcome: "network")
                continuation.finish(throwing: RemoteError.network(error.localizedDescription))
                return
            }
            let promptTools = tools.isEmpty ? self.promptTools : tools
            // The tool block is the local model's: the same wording and the same JSON, so the server's own template renders what the
            // on-device template does (`ToolSpec.forLocal`, `openAIFunction`).
            let toolValues = promptTools.map(\.forLocal).map(\.openAIFunction)   // once per request
            let wired = wireMessages(messages, tools: promptTools)
            let cut = cutHistory
            let carriedRecall = messages.last(where: { $0.role == .user }).map { RecallBlock.carriesBlock($0.content) } ?? false
            let measurementKey = Self.measurementKey(cfg)
            let includeUsage = !usageRefused.contains(measurementKey)
            let thinkingOffNow = thinkingOff()
            let timeout = requestTimeout
            let sc = URLSessionConfiguration.ephemeral
            sc.waitsForConnectivity = false
            sc.timeoutIntervalForRequest = timeout
            let session = URLSession(configuration: sc)
            activeSession = session

            let task = Task.detached { [weak self] in
                // The JPEGs, base64 and JSON of the images are made here, off the main actor: the router's first-content budget is
                // already running, and a body built on a busy main actor used up part of it.
                // No round left (the caller offers no tools, the prompt still shows them): the model may not open another call.
                let callsAllowed = !tools.isEmpty
                var openerToken: Int?
                if !callsAllowed, !toolValues.isEmpty, cfg.serverType == .llamaCpp { openerToken = await self?.openerToken(cfg, timeout: timeout) }
                let sent = await cut?(wired) ?? wired
                let body = Self.requestBody(messages: sent, params: params, config: cfg, thinkingOff: thinkingOffNow, tools: toolValues,
                                            callsAllowed: callsAllowed, openerToken: openerToken, includeUsage: includeUsage)
                let bodyWithoutUsage = includeUsage ? Self.requestBody(messages: sent, params: params, config: cfg, thinkingOff: thinkingOffNow, tools: toolValues,
                                                                       callsAllowed: callsAllowed, openerToken: openerToken, includeUsage: false) : nil
                guard let data = Self.encode(body, tools: toolValues) else {
                    await MainActor.run {
                        guard let self, self.seq == mySeq else { return }
                        self.activeTask = nil
                        self.activeSession = nil
                    }
                    session.invalidateAndCancel()
                    continuation.finish(throwing: RemoteError.badURL("request body"))
                    return
                }
                #if DEBUG
                await MainActor.run { self?.debugLastRequestBody = data }
                #endif
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.httpBody = data
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
                // Per-packet idle timeout only; the time-to-first-content budget is the router's (R02) separate race.
                req.timeoutInterval = timeout
                // A newer request (race, fallback) cancels this one and invalidates its session: a task must not be created on an
                // invalidated session (URLSession raises). The body used to be built before the task started, which left no time for that.
                guard !Task.isCancelled else { continuation.finish(); return }
                // The same request without `stream_options`, for a server that rejects the field.
                var retry: URLRequest?
                if let without = bodyWithoutUsage, let d = Self.encode(without, tools: toolValues) { var r = req; r.httpBody = d; retry = r }
                await Self.run(session: session, request: req, retryWithoutUsage: retry, usageRefused: {
                    Task { @MainActor in self?.usageRefused.insert(measurementKey); logger.warning("[llm.remote] server refused stream_options: asked without it from now on") }
                }, tools: tools, continuation: continuation, progress: { n in
                    Task { @MainActor in
                        guard let self, self.seq == mySeq else { return }
                        self.liveTokens = n
                    }
                }, stall: { stall in
                    Task { @MainActor in
                        guard let self, self.seq == mySeq else { return }
                        self.onStall?(stall)
                    }
                }, report: { stats in
                    // Runs before the stream finishes, so a consumer that just saw the end reads current stats.
                    await MainActor.run {
                        guard let self, self.seq == mySeq else { return }
                        self.lastStats = stats
                        self.record(stats, carriedRecall: carriedRecall, key: measurementKey)
                        self.activeTask = nil
                        self.activeSession = nil
                        logger.info("[llm.remote] connect ms=\(stats.connectMs) ttft_ms=\(stats.ttftMs) tokens=\(stats.tokens) outcome=\(stats.outcome) max_gap_ms=\(stats.maxGapMs)")
                    }
                })
            }
            activeTask = task
            continuation.onTermination = { [weak self] _ in
                // Consumer stopped listening (barge-in, supersede): close the socket.
                task.cancel()
                session.invalidateAndCancel()
            }
        }
    }

    /// Read speed and first-word delays of the configured endpoint and model (context plan 4.10), by endpoint and model name.
    private var measured: [String: ReadMeasurements] = [:]
    var readMeasurements: ReadMeasurements { measured[Self.measurementKey(config())] ?? ReadMeasurements() }
    private static func measurementKey(_ c: RemoteServerConfig) -> String { c.baseURL + "|" + c.modelName }

    /// A finished request: the server's processed prompt tokens over its prompt time is the endpoint's read speed; a turn that
    /// read no recalled memory also counts as a normal turn's first-word delay.
    private func record(_ stats: RemoteTurnStats, carriedRecall: Bool, key: String) {
        guard stats.outcome == "ok", stats.ttftMs > 0 else { return }
        var m = measured[key] ?? ReadMeasurements()
        // The read speed is the server's own: the tokens it processed over the time that took. A prefix it served from its cache is not
        // among them, and a server that reports no timings leaves the speed unmeasured.
        m.speed.add(tokens: stats.promptTokens, seconds: stats.promptMs / 1000)
        if !carriedRecall { m.delays.add(Double(stats.ttftMs) / 1000) }
        measured[key] = m
    }

    func cancel() { cancelActive(log: true) }

    /// R02 pre-warm: a cheap `GET {base}/models` so a cold tailnet path (WireGuard wake) is up before the real
    /// request. True when the server answered at all (any HTTP status: it is reachable).
    func prewarm() async -> Bool {
        let cfg = config()
        guard let url = Self.endpoint(base: cfg.baseURL, path: "models") else { return false }
        do { try NetworkGate.allow(.remote) } catch {
            logger.info("[llm.remote] prewarm skipped: \(error.localizedDescription)")
            return false
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = 3
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        let t0 = Date()
        do {
            let (_, resp) = try await session.data(for: req)
            let ok = resp is HTTPURLResponse
            logger.info("[llm.remote] prewarm ok=\(ok) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return ok
        } catch {
            logger.info("[llm.remote] prewarm ok=false ms=\(Int(Date().timeIntervalSince(t0) * 1000)) error=\((error as NSError).code)")
            return false
        }
    }

    private func cancelActive(log: Bool) {
        guard let t = activeTask else { return }
        t.cancel()
        activeSession?.invalidateAndCancel()
        activeTask = nil
        activeSession = nil
        if log { logger.info("[llm.remote] cancelled") }
    }

    /// The whole request on a background task. Finishes `continuation` itself.
    private static func run(session: URLSession, request: URLRequest, retryWithoutUsage: URLRequest? = nil, usageRefused: @escaping @Sendable () -> Void = {},
                            tools: [ToolSpec],
                            continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation,
                            progress: @escaping @Sendable (Int) -> Void,
                            stall: @escaping @Sendable (RemoteStall) -> Void,
                            report: @escaping @Sendable (RemoteTurnStats) async -> Void) async {
        // On the main actor with no suspension before `session.bytes`: a newer request cancels this task before it invalidates the
        // session (`cancelActive`), so a cancelled task never creates a task on an invalidated session (URLSession raises).
        guard !Task.isCancelled else { continuation.finish(); return }
        var stats = RemoteTurnStats()
        let t0 = Date()
        func ms(_ d: Date = Date()) -> Int { Int(d.timeIntervalSince(t0) * 1000) }
        let clock = StallClock()
        var watchdog: Task<Void, Never>?
        defer { watchdog?.cancel(); session.finishTasksAndInvalidate() }

        func fail(_ e: Error) async {
            let mapped = Self.mapError(e)
            stats.outcome = (mapped as? RemoteError)?.reason ?? "error"
            await report(stats)
            continuation.finish(throwing: mapped)
        }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            stats.connectMs = ms()
            guard let http = response as? HTTPURLResponse else { return await fail(RemoteError.network("not an HTTP response")) }
            guard (200..<300).contains(http.statusCode) else {
                var errBody = [UInt8]()
                for try await b in bytes { errBody.append(b); if errBody.count >= 4096 { break } }
                let detail = Self.errorDetail(errBody)
                // A server that does not know `stream_options`: the same request goes once more without it, and later ones to this endpoint too.
                if [400, 422].contains(http.statusCode), detail.contains("stream_options"), let retry = retryWithoutUsage {
                    usageRefused()
                    return await Self.run(session: session, request: retry, tools: tools, continuation: continuation, progress: progress, stall: stall, report: report)
                }
                return await fail(http.statusCode == 401 ? RemoteError.unauthorized(detail) : RemoteError.http(status: http.statusCode, detail: detail))
            }

            var parser = SSEParser()
            var think = ThinkFilter()
            var sawDone = false, sawFinish = false
            var finishReason: String?
            var started = false
            var acc = OpenAIToolCallAccumulator()
            var lastContent: Date?

            // The stall watchdog only runs once the reply has started (before that, R02's budget rules): content or a tool call.
            func startWatchdog() {
                guard !started else { return }
                started = true
                watchdog = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(100))
                        if let s = clock.poll() { stall(s) }
                    }
                }
            }

            func handle(_ events: [SSEEvent]) throws {
                for ev in events {
                    let payload = ev.data.trimmingCharacters(in: .whitespaces)
                    if payload == "[DONE]" { sawDone = true; return }
                    guard let d = payload.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
                    if let err = obj["error"] as? [String: Any] {
                        throw RemoteError.server((err["message"] as? String) ?? "error")
                    }
                    if let t = obj["timings"] as? [String: Any], let n = (t["prompt_n"] as? NSNumber)?.intValue, let ms = (t["prompt_ms"] as? NSNumber)?.doubleValue {
                        stats.promptTokens = n; stats.promptMs = ms
                    }
                    if let u = obj["usage"] as? [String: Any], let usage = RemoteUsage(u) { stats.usage = usage }
                    guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
                    if let delta = choice["delta"] as? [String: Any] {
                        let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
                        if let r = reasoning, !r.isEmpty {
                            stats.reasoningDeltas += 1
                            if clock.touch() { stall(.recovered) }
                            continuation.yield(.reasoning)
                        }
                        if let tc = delta["tool_calls"] as? [[String: Any]], !tc.isEmpty {
                            if !started { stats.ttftMs = ms(); continuation.yield(.toolCallStarted) }
                            startWatchdog()
                            acc.add(tc)
                            if clock.touch() { stall(.recovered) }
                        }
                        if let c = delta["content"] as? String, !c.isEmpty {
                            let now = Date()
                            if let last = lastContent { stats.maxGapMs = max(stats.maxGapMs, Int(now.timeIntervalSince(last) * 1000)) }
                            if !started { stats.ttftMs = ms(now) }
                            startWatchdog()
                            lastContent = now
                            if clock.touch() { stall(.recovered) }
                            stats.tokens += 1
                            progress(stats.tokens)
                            let clean = think.feed(c)
                            if !clean.isEmpty { continuation.yield(.token(clean)) }
                        }
                    }
                    if let fr = choice["finish_reason"], !(fr is NSNull) { sawFinish = true; finishReason = fr as? String }
                }
            }
            clock.touch()
            var chunk = [UInt8]()
            chunk.reserveCapacity(512)
            for try await b in bytes {
                chunk.append(b)
                // Hand over what is buffered whenever the stream pauses at a newline (one SSE line at a time).
                if b == 0x0A || b == 0x0D || chunk.count >= 512 {
                    try handle(parser.feed(chunk))
                    chunk.removeAll(keepingCapacity: true)
                    if sawDone { break }
                }
            }
            try Task.checkCancellation()
            if !sawDone {
                try handle(parser.feed(chunk))
                if !sawDone { try handle(parser.finish()) }
            }
            let tail = think.finish()
            if !tail.isEmpty { continuation.yield(.token(tail)) }
            guard sawDone || sawFinish else { return await fail(RemoteError.truncated) }
            if !acc.isEmpty {
                // A step with calls is a normal end (finish_reason "tool_calls", or "stop" from servers that say so) and is
                // delivered once, complete. A cut-off step (length, or no finish_reason at all) never yields partial calls.
                let complete = finishReason == "tool_calls" || finishReason == "stop"
                if complete {
                    let calls = acc.calls(tools: tools)
                    logger.info("[llm.remote] tool calls=\(calls.count) names=\(calls.map(\.name).joined(separator: ","))")
                    if !calls.isEmpty { continuation.yield(.toolCalls(calls)) }
                } else {
                    logger.warning("[llm.remote] tool calls dropped: finish_reason=\(finishReason ?? "none")")
                    if stats.tokens == 0 { return await fail(RemoteError.truncated) }
                }
            }
            stats.outcome = "ok"
            await report(stats)
            continuation.finish()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                stats.outcome = "cancelled"
                await report(stats)
                continuation.finish()
                return
            }
            await fail(error)
        }
    }

    nonisolated static func mapError(_ e: Error) -> Error {
        if let r = e as? RemoteError { return r }
        if let u = e as? URLError {
            if u.code == .timedOut { return RemoteError.timeout }
            return RemoteError.network(u.localizedDescription)
        }
        return RemoteError.network(e.localizedDescription)
    }

    /// `{"error":{"message":"..."}}` -> the message; otherwise the first line of the body.
    nonisolated static func errorDetail(_ body: [UInt8]) -> String {
        guard !body.isEmpty else { return "" }
        if let obj = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] {
            if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
            if let m = obj["error"] as? String { return m }
            if let m = obj["message"] as? String { return m }
        }
        return String(String(decoding: body, as: UTF8.self).prefix(200))
    }
}

/// Last-content timestamp and stall state shared between the byte loop and the stall watchdog.
private final class StallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var level = 0   // 0 ok, 1 suspected, 2 confirmed

    /// Content arrived. True when that ends an open stall.
    @discardableResult func touch() -> Bool {
        lock.lock(); defer { lock.unlock() }
        last = Date()
        defer { level = 0 }
        return level != 0
    }

    /// Watchdog tick: the next stall transition, if any.
    func poll() -> RemoteStall? {
        lock.lock(); defer { lock.unlock() }
        let gap = Date().timeIntervalSince(last)
        if level == 1, gap >= RemoteOpenAIProvider.stallGap + RemoteOpenAIProvider.confirmAfter { level = 2; return .confirmed }
        if level == 0, gap >= RemoteOpenAIProvider.stallGap { level = 1; return .suspected }
        return nil
    }
}


// MARK: The report decision (spec K, step one)

extension RemoteOpenAIProvider {
    /// A llama.cpp server counts tokens with its own `/tokenize`; nil when the server cannot (the caller counts characters, an upper bound).
    nonisolated static func tokenCount(_ text: String, config cfg: RemoteServerConfig) async -> Int? {
        guard cfg.serverType == .llamaCpp, let root = serverRoot(base: cfg.baseURL), let url = URL(string: root + "/tokenize"),
              let body = try? JSONSerialization.data(withJSONObject: ["content": text, "parse_special": false]) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = cfg.timeoutSeconds
        let session = URLSession(configuration: sc)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, resp) = try? await session.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let tokens = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["tokens"] as? [Any] else { return nil }
        return tokens.count
    }

    /// The decision's `max_tokens` on this endpoint: the server's tokens of `[quiet]` plus those of the longest first mood tag. Only counts the
    /// server gave are kept; a cancelled request throws.
    private func decisionMaxTokens(_ cfg: RemoteServerConfig) async throws -> Int {
        let key = cfg.baseURL + "|" + cfg.modelName
        if let known = decisionBounds[key] { return known }
        let quiet = await Self.tokenCount(PerceptionPrompt.quiet, config: cfg)
        let tag = await Self.tokenCount(PerceptionDecision.longestTag, config: cfg)
        try Task.checkCancellation()
        let n = PerceptionDecision.maxTokens(quiet: quiet ?? PerceptionPrompt.quiet.count, tag: tag ?? PerceptionDecision.longestTag.count)
        if quiet != nil, tag != nil { decisionBounds[key] = n }
        return n
    }

    /// One plain request with the messages and tools a turn would send: the lowest temperature, a short `max_tokens`, thinking off, the tools in the
    /// prompt and no call allowed. It touches no turn (its stream, its stats and its measurements are not used). Returns the model's text and the
    /// `max_tokens` it carried.
    /// `maxTokens` given: the same request with that bound instead (the low-temperature line of a decided report, `ProactiveRetry`).
    func decide(messages: [ChatMessage], tools: [ToolSpec], maxTokens bound: Int? = nil) async throws -> (text: String, maxTokens: Int) {
        let cfg = config()
        guard Self.endpoint(base: cfg.baseURL, path: "chat/completions") != nil else { throw RemoteError.badURL(cfg.baseURL) }
        do { try NetworkGate.allow(.remote) } catch { throw RemoteError.network(error.localizedDescription) }
        let toolValues = tools.map(\.forLocal).map(\.openAIFunction)
        let wired = wireMessages(messages, tools: tools)
        let sent = await cutHistory?(wired) ?? wired   // the cut the turn's own request takes: the same messages, so the turn's request then repeats this one's prefix
        let maxTokens: Int
        if let bound { maxTokens = bound } else { maxTokens = try await decisionMaxTokens(cfg) }
        var opener: Int?
        if !toolValues.isEmpty, cfg.serverType == .llamaCpp { opener = await openerToken(cfg, timeout: cfg.timeoutSeconds) }
        guard let data = Self.completionBody(messages: sent, params: PerceptionDecision.sampling(maxTokens: maxTokens), config: cfg, thinkingOff: true,
                                             tools: toolValues, callsAllowed: false, openerToken: opener) else { throw RemoteError.badURL("request body") }
        try Task.checkCancellation()
        #if DEBUG
        debugRequestOrder.append(bound == nil ? "decision" : "lowTemp")
        if bound == nil { debugLastDecisionBody = data }
        #endif
        let out = try await Self.complete(body: data, config: cfg)
        return (out.text, maxTokens)
    }
}
