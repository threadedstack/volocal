import XCTest
import Network
import CryptoKit
@testable import Volocal

/// Minimal real HTTP/1.1 server on loopback with Range support, so the downloader runs against actual sockets.
final class RangeServer: @unchecked Sendable {
    enum Mode { case normal, html, ignoreRange, etagChanged }
    var body: Data
    var mode: Mode = .normal
    /// Close the connection after this many body bytes (first request only), to interrupt a download.
    var cutAfter: Int?
    /// Send the body in 64 KB pieces, `slowMs` apart (lets a test act while the transfer is running).
    var slowMs: Int = 0
    private(set) var requests: [String] = []
    private let lock = NSLock()
    private let listener: NWListener
    private let q = DispatchQueue(label: "loopback")
    private(set) var port: UInt16 = 0

    init(body: Data) throws {
        self.body = body
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws {
        let ready = expectationlessWait()
        listener.newConnectionHandler = { [weak self] c in self?.handle(c) }
        listener.stateUpdateHandler = { s in if case .ready = s { ready.signal() } }
        listener.start(queue: q)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }
    private func expectationlessWait() -> DispatchSemaphore { DispatchSemaphore(value: 0) }
    func stop() { listener.cancel() }
    func url(_ name: String = "model.gguf") -> URL { URL(string: "http://127.0.0.1:\(port)/\(name)")! }
    var rangeHeaders: [String?] {
        lock.lock(); defer { lock.unlock() }
        return requests.map { r in r.split(separator: "\r\n").first { $0.lowercased().hasPrefix("range:") }.map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) } }
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: q)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else { c.cancel(); return }
            self.lock.lock(); self.requests.append(req); let first = self.requests.count == 1; self.lock.unlock()
            self.respond(c, req, first: first)
        }
    }

    private func respond(_ c: NWConnection, _ req: String, first: Bool) {
        var start = 0
        if let line = req.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }),
           let eq = line.firstIndex(of: "="), let n = Int(line[line.index(after: eq)...].split(separator: "-").first ?? "") { start = n }
        let total = body.count
        var status = "200 OK"; var head = ""; var payload = body
        switch mode {
        case .html:
            let h = Data("<html>nope</html>".utf8)
            c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(h.count)\r\nConnection: close\r\n\r\n".utf8) + h, completion: .contentProcessed { _ in c.cancel() })
            return
        case .ignoreRange:
            start = 0
        case .etagChanged, .normal: break
        }
        if start > 0 && start < total {
            status = "206 Partial Content"
            head += "Content-Range: bytes \(start)-\(total - 1)/\(total)\r\n"
            payload = body.subdata(in: start..<total)
        }
        head += "ETag: \"v1\"\r\nContent-Type: application/octet-stream\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data("HTTP/1.1 \(status)\r\n\(head)".utf8)
        if first, let cut = cutAfter {
            out += payload.prefix(cut)
            // FIN after the bytes (final message), not a bare cancel: a cancel can RST away data the client has not read yet.
            c.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })   // closes mid-body
        } else if slowMs > 0 {
            let piece = 64 * 1024
            c.send(content: Data("HTTP/1.1 \(status)\r\n\(head)".utf8), completion: .contentProcessed { _ in })
            func send(_ off: Int) {
                guard off < payload.count else { c.cancel(); return }
                let end = min(off + piece, payload.count)
                c.send(content: payload.subdata(in: off..<end), completion: .contentProcessed { [weak self] err in
                    guard err == nil, let self else { return }
                    self.q.asyncAfter(deadline: .now() + .milliseconds(self.slowMs)) { send(end) }
                })
            }
            send(0)
        } else {
            out += payload
            c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

/// Answers a GitHub release URL with a redirect to `objects.githubusercontent.com` whose request carries the original request's
/// headers and an Authorization header, then serves the body there.
final class GitHubRedirectStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request)
        let url = request.url!
        if url.host == "github.com" {
            var next = URLRequest(url: URL(string: "https://objects.githubusercontent.com/release-asset")!)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            next.setValue("Bearer hf_secret", forHTTPHeaderField: "Authorization")   // a header the redirect carried over: the delegate must drop it
            let r = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": next.url!.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: r)
            return
        }
        let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                headerFields: ["Content-Length": "\(Self.body.count)", "Content-Type": "application/octet-stream"])!
        client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// target: sim
@MainActor
final class DownloaderTests: XCTestCase {
    private var dir: URL!
    private var server: RangeServer!
    private var payload: Data!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 3 MB: GGUF magic + deterministic pseudo-random bytes.
        var d = Data("GGUF".utf8)
        var x: UInt64 = 0x9E3779B97F4A7C15
        for _ in 0..<(3 * 1024 * 1024 / 8) { x = x &* 6364136223846793005 &+ 1442695040888963407; withUnsafeBytes(of: x) { d.append(contentsOf: $0) } }
        payload = d
        server = try RangeServer(body: payload)
        try await server.start()
    }
    override func tearDown() async throws { server.stop(); try? FileManager.default.removeItem(at: dir) }

    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    private func spec(size: Int64? = nil, sha256: String? = nil) -> DownloadSpec {
        DownloadSpec(repo: "acme/tiny-GGUF", file: "tiny-Q4.gguf", size: size ?? Int64(payload.count), sha256: sha256 ?? sha(payload), url: server.url())
    }
    private func downloader(free: @escaping @Sendable () -> Int64 = { 10_000_000_000 }, raw: @escaping @Sendable () -> Int64 = { 10_000_000_000 }) -> ModelDownloader {
        ModelDownloader(store: ModelFileStore(root: dir), freeForPreflight: free, freeRaw: raw, sessionConfig: nil, tokenProvider: { nil },
                        setIdleTimerDisabled: { _ in }, persistQueue: true, progressInterval: .milliseconds(50), retryDelay: { _ in .milliseconds(10) }, reserveCheckBytes: 256 * 1024)
    }

    func testInterruptedAt40PercentResumesWithRangeAndHashMatches() async throws {
        server.cutAfter = payload.count * 4 / 10
        let d = downloader()
        let s = spec()
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .done, "state=\(String(describing: it?.state))")
        XCTAssertGreaterThan(it?.resumedFromBytes ?? 0, 0, "resumed from the .part")
        XCTAssertEqual(server.rangeHeaders.count, 2)
        XCTAssertNotNil(server.rangeHeaders[1], "second request carries Range")
        let final = d.store.finalURL(repo: s.repo, file: s.file)
        XCTAssertEqual(sha(try Data(contentsOf: final)), sha(payload))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.partURL(repo: s.repo, file: s.file).path))
        XCTAssertEqual(d.store.scan().map(\.relativePath), ["hf/acme/tiny-GGUF/tiny-Q4.gguf"])
    }

    func testServerIgnoringRangeRestartsFromZero() async throws {
        server.cutAfter = payload.count / 2
        server.mode = .ignoreRange
        let d = downloader(); let s = spec()
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .done)
        XCTAssertEqual(it?.resumedFromBytes, 0, "a 200 restarts from zero")
        XCTAssertEqual(sha(try Data(contentsOf: d.store.finalURL(repo: s.repo, file: s.file))), sha(payload))
    }

    func testHTMLBodyIsRejectedAndNothingInstalled() async throws {
        server.mode = .html
        let d = downloader(); let s = spec()
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .failed(.html))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.finalURL(repo: s.repo, file: s.file).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.partURL(repo: s.repo, file: s.file).path))
    }

    func testWrongSizeIsRejected() async throws {
        let d = downloader(); let s = spec(size: Int64(payload.count) + 5_000)
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        guard case .failed(.sizeMismatch)? = it?.state else { return XCTFail("state=\(String(describing: it?.state))") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.finalURL(repo: s.repo, file: s.file).path))
    }

    func testBitFlippedFileFailsSha256AndIsRemoved() async throws {
        let d = downloader()
        let s = spec(sha256: sha(payload.dropLast(1) + [payload.last! ^ 0x01]))
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .failed(.hashMismatch))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.finalURL(repo: s.repo, file: s.file).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.store.partURL(repo: s.repo, file: s.file).path))
    }

    func testMissingChecksumIsRefused() async throws {
        let d = downloader()
        var s = spec(); s.sha256 = nil
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .failed(.noChecksum))
    }

    func testPreflightCountsThePartAndRefusesWhenTooSmall() async throws {
        let s = spec()
        let low = downloader(free: { 100 * 1_048_576 })     // < 200 MB base requirement
        low.enqueue(s)
        let it = await low.wait(id: s.id)
        guard case .failed(.diskFull(let need, let free))? = it?.state else { return XCTFail("state=\(String(describing: it?.state))") }
        XCTAssertEqual(free, 100 * 1_048_576)
        XCTAssertGreaterThan(need, 200 * 1_048_576)
        // A nearly complete part needs only ~(remaining*1.1 + 200 MB): 250 MB free is enough for it.
        let store = ModelFileStore(root: dir)
        try store.prepareDirectory(for: store.finalURL(repo: s.repo, file: s.file))
        try payload.prefix(payload.count - 1000).write(to: store.partURL(repo: s.repo, file: s.file))
        let near = downloader(free: { 250 * 1_048_576 })
        near.enqueue(s)
        let it2 = await near.wait(id: s.id)
        XCTAssertEqual(it2?.state, .done)
    }

    func testReserveStopOnLowDiskKeepsResumablePart() async throws {
        // Raw free space reports below the 64 MB reserve once writing starts: stop with diskFull, keep the .part.
        let d = downloader(raw: { 10 * 1_048_576 })
        let s = spec()
        d.enqueue(s, skipPreflight: true)
        let it = await d.wait(id: s.id)
        guard case .failed(.diskFull)? = it?.state else { return XCTFail("state=\(String(describing: it?.state))") }
        let part = d.store.partURL(repo: s.repo, file: s.file)
        let size = d.store.size(of: part)
        XCTAssertGreaterThan(size, 0)
        XCTAssertEqual(try Data(contentsOf: part), payload.prefix(Int(size)), "the kept .part is a valid prefix of the file")
        // Space frees up: the next attempt resumes and completes.
        let d2 = downloader()
        d2.enqueue(s)
        let it2 = await d2.wait(id: s.id)
        XCTAssertEqual(it2?.state, .done)
        XCTAssertEqual(it2?.resumedFromBytes, size)
    }

    func testAResumedDownloadReportsItsStartingBytesFromTheFirstStateChange() async throws {
        let d = downloader(raw: { 10 * 1_048_576 })
        let s = spec()
        d.enqueue(s, skipPreflight: true)
        _ = await d.wait(id: s.id)
        let size = d.store.size(of: d.store.partURL(repo: s.repo, file: s.file))
        XCTAssertGreaterThan(size, 0)
        server.slowMs = 50
        let d2 = ModelDownloader(store: ModelFileStore(root: dir), freeForPreflight: { 10_000_000_000 }, freeRaw: { 10_000_000_000 }, sessionConfig: nil, tokenProvider: { nil },
                                 setIdleTimerDisabled: { _ in }, persistQueue: true, progressInterval: .seconds(3600), retryDelay: { _ in .milliseconds(10) }, reserveCheckBytes: 256 * 1024)
        d2.enqueue(s)
        var seen: DownloadItem?
        for _ in 0..<5000 where seen == nil {
            if let it = d2.item(s.id), it.state == .downloading { seen = it } else { try await Task.sleep(for: .milliseconds(1)) }
        }
        XCTAssertEqual(seen?.resumedFromBytes, size, "no progress tick has run yet")
        d2.cancel(id: s.id)
    }

    func testCancelRemovesPartUnlessKeepPartial() async throws {
        server.cutAfter = payload.count / 2
        let s = spec()
        // Pause the loop after the cut by making the second attempt wait on the retry delay, then cancel.
        let slow = ModelDownloader(store: ModelFileStore(root: dir), freeForPreflight: { 10_000_000_000 }, freeRaw: { 10_000_000_000 },
                                   tokenProvider: { nil }, setIdleTimerDisabled: { _ in }, persistQueue: false,
                                   progressInterval: .milliseconds(50), retryDelay: { _ in .seconds(30) })
        slow.enqueue(s)
        let part = slow.store.partURL(repo: s.repo, file: s.file)
        for _ in 0..<100 where slow.store.size(of: part) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(slow.store.size(of: part), 0)
        try await Task.sleep(for: .milliseconds(300))      // the cut transfer failed; now in its retry delay
        slow.cancel(id: s.id, keepPartial: false)
        // a retry-delay sleeper notices the stop only when it wakes; cancel while not active finalises immediately
        let it = await slow.wait(id: s.id)
        XCTAssertEqual(it?.state, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "cancel removes the .part")
    }

    func testPauseOnBackgroundFlushesPartAndResumesOnActive() async throws {
        server.slowMs = 20
        let d = downloader(); let s = spec()
        d.enqueue(s)
        for _ in 0..<200 where (d.item(s.id)?.bytes ?? 0) < 128 * 1024 { try await Task.sleep(for: .milliseconds(20)) }
        d.setAppActive(false)
        for _ in 0..<200 where d.item(s.id)?.state != .paused { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(d.item(s.id)?.state, .paused)
        let part = d.store.partURL(repo: s.repo, file: s.file)
        let size = d.store.size(of: part)
        XCTAssertGreaterThan(size, 0)
        XCTAssertLessThan(size, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: part), payload.prefix(Int(size)), "flushed .part is an exact prefix")
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.store.queueURL.path), "queue persisted for relaunch")
        server.slowMs = 0
        d.setAppActive(true)
        let done = await d.wait(id: s.id)
        XCTAssertEqual(done?.state, .done)
        XCTAssertEqual(done?.resumedFromBytes, size)
    }

    func testInactiveThenImmediatelyActiveStillFinishes() async throws {
        // App launch goes inactive -> active within ~150 ms while the transfer is still unwinding its pause.
        server.slowMs = 5
        let d = downloader(); let s = spec()
        d.enqueue(s)
        for _ in 0..<200 where (d.item(s.id)?.bytes ?? 0) < 128 * 1024 { try await Task.sleep(for: .milliseconds(10)) }
        d.setAppActive(false)
        d.setAppActive(true)
        let done = await d.wait(id: s.id)
        XCTAssertEqual(done?.state, .done)
    }

    func testRelaunchResumeReadsPersistedQueue() async throws {
        let s = spec()
        let store = ModelFileStore(root: dir)
        try JSONEncoder().encode([s]).write(to: store.queueURL)
        let d = downloader()
        d.resumeInterrupted()
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .done)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.queueURL.path), "queue cleared when nothing is left")
    }

    func testHuggingFaceTokenIsNotSentToGitHubOrItsRedirect() async throws {
        GitHubRedirectStub.body = payload
        GitHubRedirectStub.seen = []
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [GitHubRedirectStub.self]
        let d = ModelDownloader(store: ModelFileStore(root: dir), freeForPreflight: { 10_000_000_000 }, freeRaw: { 10_000_000_000 }, sessionConfig: cfg,
                                tokenProvider: { "hf_secret" }, setIdleTimerDisabled: { _ in }, persistQueue: false,
                                progressInterval: .milliseconds(50), retryDelay: { _ in .milliseconds(10) }, reserveCheckBytes: 256 * 1024)
        let s = DownloadSpec(repo: "acme/tiny-GGUF", file: "tiny-Q4.gguf", size: Int64(payload.count), sha256: sha(payload),
                             url: URL(string: "https://github.com/threadedstack/volocal/releases/download/volocal-v4/tiny-Q4.gguf")!)
        d.enqueue(s)
        let it = await d.wait(id: s.id)
        XCTAssertEqual(it?.state, .done, "state=\(String(describing: it?.state))")
        XCTAssertEqual(GitHubRedirectStub.seen.compactMap(\.url?.host), ["github.com", "objects.githubusercontent.com"])
        XCTAssertTrue(GitHubRedirectStub.seen.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    func testMigrationMovesLegacyDefaultAndLocateFindsIt() throws {
        let store = ModelFileStore(root: dir)
        try payload.write(to: dir.appendingPathComponent("legacy.gguf"))
        XCTAssertEqual(store.locate(file: "legacy.gguf"), dir.appendingPathComponent("legacy.gguf").path)
        XCTAssertTrue(store.migrateLegacy(repo: "acme/legacy-GGUF", file: "legacy.gguf"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("legacy.gguf").path))
        XCTAssertEqual(store.locate(file: "legacy.gguf"), store.finalURL(repo: "acme/legacy-GGUF", file: "legacy.gguf").path)
        XCTAssertFalse(ModelFileStore.validSegments(repo: "a/b", file: "../x.gguf"))
        XCTAssertFalse(ModelFileStore.validSegments(repo: "a/../b", file: "x.gguf"))
    }
}
