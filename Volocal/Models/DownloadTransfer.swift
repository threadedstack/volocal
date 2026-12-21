import Foundation
import CryptoKit

private let logger = VLog.logger("dl")

enum DownloadError: Error, Equatable, CustomStringConvertible, Sendable {
    case diskFull(need: Int64, free: Int64)
    case http(Int)
    case unauthorized
    case urlExpired(Int)
    case html
    case sizeMismatch(got: Int64, expected: Int64)
    case badMagic
    case hashMismatch
    case noChecksum
    case invalidSpec(String)
    case rangeRejected(String)
    case network(code: Int, message: String)

    var code: String {
        switch self {
        case .diskFull: return "diskFull"
        case .http(let s): return "http\(s)"
        case .unauthorized: return "unauthorized"
        case .urlExpired: return "urlExpired"
        case .html: return "html"
        case .sizeMismatch: return "sizeMismatch"
        case .badMagic: return "badMagic"
        case .hashMismatch: return "hashMismatch"
        case .noChecksum: return "noChecksum"
        case .invalidSpec: return "invalidSpec"
        case .rangeRejected: return "rangeRejected"
        case .network: return "network"
        }
    }

    var description: String {
        switch self {
        case .diskFull(let n, let f): return "not enough storage: need \(n / 1_048_576) MB, free \(f / 1_048_576) MB"
        case .http(let s): return "server answered HTTP \(s)"
        case .unauthorized: return "HuggingFace refused the request (gated repo or bad token)"
        case .urlExpired(let s): return "download link expired (HTTP \(s))"
        case .html: return "server returned a web page instead of a model file"
        case .sizeMismatch(let g, let e): return "downloaded size \(g) does not match expected \(e)"
        case .badMagic: return "file is not a GGUF model"
        case .hashMismatch: return "sha256 mismatch: the file is corrupt"
        case .noChecksum: return "no sha256 available for this file, refusing to install unverified weights"
        case .invalidSpec(let m): return "invalid download: \(m)"
        case .rangeRejected(let m): return "server rejected the resume range: \(m)"
        case .network(_, let m): return "network error: \(m)"
        }
    }

    /// Worth an automatic retry that resumes from the `.part`.
    var isTransient: Bool {
        if case .network(let c, _) = self {
            return [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost,
                    NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed, NSURLErrorResourceUnavailable].contains(c)
                || c == NSURLErrorCannotParseResponse || c == NSURLErrorBadServerResponse
        }
        return false
    }
}

/// One HTTP transfer of a model file into its `.part`, as a `URLSessionDataDelegate` data task (R3-25): chunks
/// (16-256 KB) arrive on the delegate queue, are hashed and appended on a writer queue in 256 KB-aligned `FileHandle`
/// writes, and the task is suspended/resumed around a pending-bytes high/low watermark so the writer never lags more
/// than a few MB behind the socket. `Range: bytes=<part>-` (+ `If-Range` with the stored etag) resumes: 206 appends, 200
/// truncates and restarts. The sha256 covers the whole file (the existing partial is streamed through the hasher first).
final class DownloadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Outcome: Sendable {
        var completed: Bool
        var bytesOnDisk: Int64
        var resumedFrom: Int64
        var sha256: String?
        var etag: String?
    }
    enum Stop { case pause, cancel }

    static let writeAlignment = 256 * 1024
    static let highWater = 8 * 1024 * 1024
    static let lowWater = 2 * 1024 * 1024
    static let defaultReserveCheckBytes: Int64 = 16 * 1024 * 1024

    let url: URL
    let part: URL
    let meta: URL
    let expected: Int64
    let token: String?
    let reserveBytes: Int64
    let reserveCheckBytes: Int64
    let freeBytes: @Sendable () -> Int64
    let sessionConfig: URLSessionConfiguration

    private let lock = NSLock()
    private let writerQueue = DispatchQueue(label: "volocal.dl.writer")
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var continuation: CheckedContinuation<Outcome, Error>?
    // lock-guarded
    private var pending = 0
    private var suspended = false
    private var received: Int64 = 0
    private var startOffset: Int64 = 0
    private var total: Int64 = 0
    private var etag: String?
    private var stop: Stop?
    private var failure: DownloadError?
    private var originHost: String?
    // writer-queue only
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var buffer = Data()
    private var sinceReserveCheck: Int64 = 0

    init(url: URL, part: URL, meta: URL, expected: Int64, token: String?, reserveBytes: Int64 = 64 * 1024 * 1024, reserveCheckBytes: Int64 = DownloadTransfer.defaultReserveCheckBytes,
         freeBytes: @escaping @Sendable () -> Int64 = { ModelFileStore.freeRaw() },
         sessionConfig: URLSessionConfiguration? = nil) {
        self.url = url; self.part = part; self.meta = meta; self.expected = expected; self.token = token
        self.reserveBytes = reserveBytes; self.reserveCheckBytes = reserveCheckBytes; self.freeBytes = freeBytes
        if let sessionConfig { self.sessionConfig = sessionConfig } else {
            let c = URLSessionConfiguration.default
            c.timeoutIntervalForRequest = 60
            c.timeoutIntervalForResource = 6 * 3600
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            c.urlCache = nil
            self.sessionConfig = c
        }
    }

    /// Bytes now in the file (existing partial + received this run) and the expected total.
    func snapshot() -> (bytes: Int64, total: Int64, resumedFrom: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (startOffset + received, total > 0 ? total : expected, startOffset)
    }

    func stop(_ s: Stop) {
        lock.lock(); if stop == nil { stop = s }; let t = task; lock.unlock()
        t?.cancel()
    }

    // MARK: Run

    func run() async throws -> Outcome {
        let fm = FileManager.default
        var have: Int64 = 0
        if fm.fileExists(atPath: part.path) {
            (hasher, have) = try await Task.detached { [part] in try Self.hashFile(part) }.value
            if expected > 0 && have > expected {
                try? fm.removeItem(at: part); try? fm.removeItem(at: meta)
                hasher = SHA256(); have = 0
            }
        }
        if !fm.fileExists(atPath: part.path) { guard fm.createFile(atPath: part.path, contents: nil) else { throw DownloadError.invalidSpec("cannot create \(part.lastPathComponent)") } }
        ModelFileStore.excludeFromBackup(part)
        if expected > 0 && have == expected {
            logger.info("resume from=\(have) etag=complete (part already full)")
            return Outcome(completed: true, bytesOnDisk: have, resumedFrom: have, sha256: Self.hex(hasher.finalize()), etag: Self.readMeta(meta)?.etag)
        }
        let h: FileHandle
        do { h = try FileHandle(forWritingTo: part); try h.seekToEnd() } catch { throw Self.map(error, need: expected, free: freeBytes()) }
        handle = h
        lock.lock(); startOffset = have; originHost = url.host?.lowercased(); lock.unlock()

        var req = URLRequest(url: url)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("Volocal/1.0", forHTTPHeaderField: "User-Agent")
        if let token, HFClient.isTrusted(url) { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if have > 0 {
            req.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
            if let e = Self.readMeta(meta)?.etag, !e.hasPrefix("W/") { req.setValue(e, forHTTPHeaderField: "If-Range") }
        }
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.qualityOfService = .userInitiated
        let s = URLSession(configuration: sessionConfig, delegate: self, delegateQueue: q)
        let t = s.dataTask(with: req)
        lock.lock(); session = s; task = t; let earlyStop = stop; lock.unlock()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Outcome, Error>) in
                lock.lock(); continuation = c; lock.unlock()
                if earlyStop != nil { t.cancel() }
                t.resume()
            }
        } onCancel: { [weak self] in self?.stop(.cancel) }
    }

    // MARK: Delegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let next = request.url else { completionHandler(nil); return }
        lock.lock(); let origin = originHost; lock.unlock()
        var r = request
        if next.host?.lowercased() != origin || !HFClient.isTrusted(next) { r.setValue(nil, forHTTPHeaderField: "Authorization") }
        if url.scheme == "https" && next.scheme != "https" { completionHandler(nil); return }
        completionHandler(r)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { fail(.http(0)); completionHandler(.cancel); return }
        let status = http.statusCode
        let host = http.url?.host?.lowercased()
        switch status {
        case 200, 206: break
        case 416: fail(.rangeRejected("416")); completionHandler(.cancel); return
        case 401: fail(.unauthorized); completionHandler(.cancel); return
        case 403, 410:
            fail(host == HFClient.host ? .unauthorized : .urlExpired(status)); completionHandler(.cancel); return
        default: fail(.http(status)); completionHandler(.cancel); return
        }
        if (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/html") {
            fail(.html); completionHandler(.cancel); return
        }
        lock.lock(); var have = startOffset; lock.unlock()
        var fileTotal: Int64
        if status == 206 {
            let cr = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            guard let (a, t) = Self.parseContentRange(cr), a == have else {
                fail(.rangeRejected("Content-Range '\(http.value(forHTTPHeaderField: "Content-Range") ?? "")' for offset \(have)"))
                completionHandler(.cancel); return
            }
            fileTotal = t
            logger.info("resume from=\(have) etag=ok")
        } else {
            fileTotal = http.expectedContentLength > 0 ? http.expectedContentLength : 0
            if have > 0 {
                logger.info("resume from=0 etag=mismatch (server sent 200, restarting from zero; had \(have))")
                writerQueue.sync {
                    try? handle?.truncate(atOffset: 0); try? handle?.seek(toOffset: 0)
                    hasher = SHA256(); buffer.removeAll()
                }
                have = 0
            } else {
                logger.info("start bytes=\(fileTotal)")
            }
        }
        if expected > 0, fileTotal > 0, Double(abs(fileTotal - expected)) > Double(expected) * 0.001 {
            fail(.sizeMismatch(got: fileTotal, expected: expected)); completionHandler(.cancel); return
        }
        let tag = http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "X-Linked-Etag")
        lock.lock(); startOffset = have; total = fileTotal; etag = tag; lock.unlock()
        Self.writeMeta(meta, etag: tag, size: fileTotal > 0 ? fileTotal : expected)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        pending += data.count; received += Int64(data.count)
        let shouldSuspend = pending > Self.highWater && !suspended
        if shouldSuspend { suspended = true }
        lock.unlock()
        if shouldSuspend { dataTask.suspend() }
        writerQueue.async { [self] in
            write(data)
            lock.lock()
            pending -= data.count
            let shouldResume = suspended && pending < Self.lowWater
            if shouldResume { suspended = false }
            lock.unlock()
            if shouldResume { dataTask.resume() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        // Queued behind every write already submitted, so the file is complete when this runs.
        writerQueue.async { [self] in
            lock.lock()
            let stopped = stop; let failed = failure; let have = startOffset; let got = received; let tot = total; let tag = etag
            let c = continuation; continuation = nil
            lock.unlock()
            flushRemainder()
            try? handle?.close(); handle = nil
            let disk = have + got
            if let failed { c?.resume(throwing: failed); return }
            if stopped != nil { c?.resume(returning: Outcome(completed: false, bytesOnDisk: disk, resumedFrom: have, sha256: nil, etag: tag)); return }
            if let error {
                c?.resume(throwing: DownloadError.network(code: (error as NSError).code, message: error.localizedDescription)); return
            }
            if tot > 0 && disk != tot {
                c?.resume(throwing: DownloadError.network(code: NSURLErrorNetworkConnectionLost, message: "stream ended at \(disk) of \(tot) bytes")); return
            }
            c?.resume(returning: Outcome(completed: true, bytesOnDisk: disk, resumedFrom: have, sha256: Self.hex(hasher.finalize()), etag: tag))
        }
    }

    // MARK: Writer (writerQueue only)

    private func hasFailed() -> Bool { lock.lock(); defer { lock.unlock() }; return failure != nil }

    private func write(_ data: Data) {
        guard !hasFailed(), handle != nil else { return }
        hasher.update(data: data)
        buffer.append(data)
        let n = buffer.count / Self.writeAlignment * Self.writeAlignment
        if n > 0 {
            do {
                try handle?.write(contentsOf: buffer.prefix(n))
                buffer = Data(buffer.dropFirst(n))
            } catch {
                failWrite(error); return
            }
            sinceReserveCheck += Int64(n)
            if sinceReserveCheck >= reserveCheckBytes {
                sinceReserveCheck = 0
                let free = freeBytes()
                if free < reserveBytes {
                    logger.warning("reserve stop free_mb=\(free / 1_048_576) reserve_mb=\(reserveBytes / 1_048_576)")
                    fail(.diskFull(need: expected, free: free))
                }
            }
        }
    }

    private func flushRemainder() {
        guard !buffer.isEmpty, let h = handle else { return }
        do { try h.write(contentsOf: buffer); buffer.removeAll() } catch { logger.warning("flush failed: \(error.localizedDescription)") }
    }

    private func failWrite(_ error: Error) {
        buffer.removeAll()   // a failed write may have landed a prefix of it; the file stays a valid prefix of the stream
        let free = freeBytes()
        let e = Self.map(error, need: expected, free: free)
        logger.warning("write failed: \(error.localizedDescription) -> \(e.code)")
        fail(e)
    }

    private func fail(_ e: DownloadError) {
        lock.lock(); if failure == nil { failure = e }; let t = task; lock.unlock()
        t?.cancel()
    }

    // MARK: Helpers

    static func map(_ error: Error, need: Int64, free: Int64) -> DownloadError {
        let ns = error as NSError
        var cur: NSError? = ns
        while let e = cur {
            if (e.domain == NSCocoaErrorDomain && (e.code == NSFileWriteOutOfSpaceError || e.code == 640)) || (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC)) {
                return .diskFull(need: need, free: free)
            }
            cur = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return .invalidSpec("file write failed: \(error.localizedDescription)")
    }

    static func parseContentRange(_ s: String) -> (Int64, Int64)? {
        // "bytes 1000-1999/2000"
        let parts = s.replacingOccurrences(of: "bytes ", with: "").split(separator: "/")
        guard parts.count == 2, let a = parts[0].split(separator: "-").first.flatMap({ Int64($0) }) else { return nil }
        return (a, Int64(parts[1]) ?? 0)
    }

    static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func hashFile(_ url: URL) throws -> (SHA256, Int64) {
        var h = SHA256(); var n: Int64 = 0
        let r = try FileHandle(forReadingFrom: url)
        defer { try? r.close() }
        while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { h.update(data: d); n += Int64(d.count) }
        return (h, n)
    }

    struct Meta: Codable { var etag: String?; var size: Int64 }
    static func readMeta(_ url: URL) -> Meta? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Meta.self, from: $0) } }
    static func writeMeta(_ url: URL, etag: String?, size: Int64) {
        if let d = try? JSONEncoder().encode(Meta(etag: etag, size: size)) { try? d.write(to: url, options: .atomic) }
    }
}
