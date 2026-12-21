import Foundation

private let logger = VLog.logger("remote.test")

/// One entry of `GET {base}/models`. `nCtx` is llama.cpp's `meta.n_ctx` (the server's running context), `nCtxTrain`
/// the model's trained context; both nil for servers that do not report them.
struct RemoteModelInfo: Equatable, Sendable {
    var id: String
    var nCtx: Int?
    var nCtxTrain: Int?
}

/// Outcome of Settings > Remote > Test connection (R03). `error` is the user-facing reason when `ok` is false.
struct RemoteTestResult: Equatable, Sendable {
    var ok = false
    var latencyMs = 0
    var modelCount = 0
    var models: [RemoteModelInfo] = []
    /// Whether the configured model name appears in the list (nil when the list is empty). Informational: llama.cpp
    /// serves whatever it loaded regardless of the name.
    var modelListed: Bool?
    /// Set only when a completion probe was requested.
    var probeOk: Bool?
    var probeMs: Int?
    var error: String?
    /// `RemoteError.reason` (or `config`/`keychain`) so callers can tell the failure classes apart.
    var reason: String?

    var json: [String: Any] {
        var o: [String: Any] = ["ok": ok, "latencyMs": latencyMs, "modelCount": modelCount]
        if let error { o["error"] = error }
        if let reason { o["reason"] = reason }
        if let modelListed { o["modelListed"] = modelListed }
        if let probeOk { o["probeOk"] = probeOk }
        if let probeMs { o["probeMs"] = probeMs }
        return o
    }
}

/// Connection check and model listing for an OpenAI-compatible server (llama.cpp, Ollama, LM Studio, OpenAI...).
enum RemoteDiagnostics {
    /// Why `config` cannot be used at all, or nil when it looks usable: scheme must be http(s), the host non-empty.
    static func validate(_ config: RemoteServerConfig) -> String? {
        let raw = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "Enter the server URL, e.g. http://100.119.72.125:8080/v1." }
        guard let u = URL(string: raw), let scheme = u.scheme?.lowercased() else {
            return "The URL needs a scheme: start it with http:// or https://."
        }
        guard ["http", "https"].contains(scheme) else { return "Unsupported scheme \"\(scheme)\": use http:// or https://." }
        guard let host = u.host, !host.isEmpty else { return "The URL has no host name or address." }
        if let port = u.port, !(1...65535).contains(port) { return "Port \(port) is out of range (1-65535)." }
        return nil
    }

    /// Parses a `/models` body: OpenAI shape `data[].id` (llama.cpp adds `meta.n_ctx`), falling back to the older
    /// llama.cpp / Ollama `models[].name|model` list. Nil when the body is not a model list at all.
    static func parseModels(_ body: Data) -> [RemoteModelInfo]? {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        if let data = obj["data"] as? [[String: Any]] {
            return data.compactMap { m in
                guard let id = m["id"] as? String, !id.isEmpty else { return nil }
                let meta = m["meta"] as? [String: Any]
                return RemoteModelInfo(id: id, nCtx: (meta?["n_ctx"] as? NSNumber)?.intValue,
                                       nCtxTrain: (meta?["n_ctx_train"] as? NSNumber)?.intValue)
            }
        }
        if let models = obj["models"] as? [[String: Any]] {
            return models.compactMap { m in
                guard let id = (m["model"] as? String) ?? (m["name"] as? String), !id.isEmpty else { return nil }
                return RemoteModelInfo(id: id)
            }
        }
        return nil
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let sc = URLSessionConfiguration.ephemeral
        sc.waitsForConnectivity = false
        sc.timeoutIntervalForRequest = timeout
        sc.timeoutIntervalForResource = timeout
        return URLSession(configuration: sc)
    }

    private static func request(_ url: URL, config: RemoteServerConfig, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        if !config.apiKey.isEmpty { req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// `GET {base}/models`. Throws a `RemoteError`.
    static func listModels(config: RemoteServerConfig, timeout: TimeInterval = 8) async throws -> [RemoteModelInfo] {
        if let bad = validate(config) { throw RemoteError.badURL(bad) }
        guard let url = RemoteOpenAIProvider.endpoint(base: config.baseURL, path: "models") else { throw RemoteError.badURL(config.baseURL) }
        let s = session(timeout: timeout)
        defer { s.finishTasksAndInvalidate() }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await s.data(for: request(url, config: config, timeout: timeout)) } catch { throw RemoteOpenAIProvider.mapError(error) }
        guard let http = response as? HTTPURLResponse else { throw RemoteError.network("not an HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let detail = RemoteOpenAIProvider.errorDetail(Array(data.prefix(4096)))
            throw http.statusCode == 401 || http.statusCode == 403 ? RemoteError.unauthorized(detail) : RemoteError.http(status: http.statusCode, detail: detail)
        }
        guard let models = parseModels(data) else { throw RemoteError.server("the server answered but not with a model list (is the URL the API root, e.g. .../v1?)") }
        return models
    }

    /// One non-streaming completion of 1 token against `config.modelName`. Throws a `RemoteError`.
    static func probeCompletion(config: RemoteServerConfig, timeout: TimeInterval = 20) async throws {
        guard let url = RemoteOpenAIProvider.endpoint(base: config.baseURL, path: "chat/completions") else { throw RemoteError.badURL(config.baseURL) }
        var req = request(url, config: config, timeout: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["model": config.modelName, "stream": false, "max_tokens": 1,
                                                                   "messages": [["role": "user", "content": "hi"]]] as [String: Any])
        let s = session(timeout: timeout)
        defer { s.finishTasksAndInvalidate() }
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await s.data(for: req) } catch { throw RemoteOpenAIProvider.mapError(error) }
        guard let http = response as? HTTPURLResponse else { throw RemoteError.network("not an HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let detail = RemoteOpenAIProvider.errorDetail(Array(data.prefix(4096)))
            throw http.statusCode == 401 || http.statusCode == 403 ? RemoteError.unauthorized(detail) : RemoteError.http(status: http.statusCode, detail: detail)
        }
    }

    /// The Test connection button: validates the config, lists models (timed), optionally runs the 1-token probe.
    /// `keyError` is `SettingsStore.keychainReadError`: with the API key unknown nothing is sent.
    static func testConnection(config: RemoteServerConfig, probe: Bool = false, keyError: String? = nil,
                               timeout: TimeInterval = 8) async -> RemoteTestResult {
        var r = RemoteTestResult()
        func finish() -> RemoteTestResult {
            logger.info("[remote.test] ok=\(r.ok) latency_ms=\(r.latencyMs) models=\(r.modelCount) reason=\(r.reason ?? "-") error=\(r.error ?? "-")")
            if r.ok { NotificationCenter.default.post(name: .remoteTestSucceeded, object: nil) }
            return r
        }
        if let keyError { r.error = "The API key could not be read from the Keychain (\(keyError)); nothing was sent."; r.reason = "keychain"; return finish() }
        if let bad = validate(config) { r.error = bad; r.reason = "config"; return finish() }
        let t0 = Date()
        do {
            let models = try await listModels(config: config, timeout: timeout)
            r.latencyMs = Int(Date().timeIntervalSince(t0) * 1000)
            r.models = models
            r.modelCount = models.count
            if !models.isEmpty { r.modelListed = models.contains { $0.id == config.modelName } }
            r.ok = true
        } catch {
            r.latencyMs = Int(Date().timeIntervalSince(t0) * 1000)
            let e = RemoteOpenAIProvider.mapError(error)
            r.error = e.localizedDescription
            r.reason = (e as? RemoteError)?.reason ?? "error"
            return finish()
        }
        if probe {
            let p0 = Date()
            do {
                try await probeCompletion(config: config)
                r.probeOk = true
            } catch {
                let e = RemoteOpenAIProvider.mapError(error)
                r.probeOk = false; r.ok = false
                r.error = "Model list OK but a test completion failed: \(e.localizedDescription)"
                r.reason = (e as? RemoteError)?.reason ?? "error"
            }
            r.probeMs = Int(Date().timeIntervalSince(p0) * 1000)
        }
        return finish()
    }
}

extension Notification.Name {
    /// A successful Test connection: the router resets its circuit breaker (R02).
    static let remoteTestSucceeded = Notification.Name("volocal.remoteTestSucceeded")
}
