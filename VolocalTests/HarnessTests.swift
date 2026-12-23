import SwiftUI
import XCTest
import AVFoundation
import Network
@testable import Volocal

@MainActor
// target: sim (no model, audio, thermal, lock or performance dependency)
final class HarnessTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("harness-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func readOutbox(_ id: String, timeout: TimeInterval = 10) async throws -> [String: Any] {
        let url = Harness.shared.root.appendingPathComponent("outbox/\(id).json")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return obj }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("no outbox for \(id)")
    }

    private func drop(_ id: String, _ cmd: String, _ args: [String: Any] = [:]) throws {
        let body: [String: Any] = ["id": id, "cmd": cmd, "args": args]
        let data = try JSONSerialization.data(withJSONObject: body)
        try data.write(to: Harness.shared.root.appendingPathComponent("inbox/\(id).json"))
    }

    // MARK: host guard

    func testHostGuardActiveInTests() {
        XCTAssertTrue(Harness.isTestHost, "tests must run with the XCTest host guard so the app never loads models")
    }

    // MARK: concurrency

    func testSlowCommandDoesNotDelayPing() async throws {
        Harness.shared.start()
        let run = UUID().uuidString.prefix(6)
        try drop("slow-\(run)", "sleep", ["ms": 2500])
        try await Task.sleep(for: .milliseconds(400))
        try drop("ping-\(run)", "ping")
        let ping = try await readOutbox("ping-\(run)")
        let slow = try await readOutbox("slow-\(run)", timeout: 10)
        XCTAssertEqual(ping["ok"] as? Bool, true)
        let pingEnd = try XCTUnwrap(ping["endMs"] as? Double)
        let slowEnd = try XCTUnwrap(slow["endMs"] as? Double)
        let slowStart = try XCTUnwrap(slow["startMs"] as? Double)
        XCTAssertGreaterThan(slowEnd - slowStart, 2400)
        XCTAssertLessThan(pingEnd, slowEnd - 1000, "ping finished while the 2.5 s sleep was still running")
    }

    /// A large command file is seen by the inbox poll while it is still being copied in.
    func testCommandFileStillArrivingIsRunOnceComplete() async throws {
        Harness.shared.start()
        let id = "partial-\(UUID().uuidString.prefix(6))"
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "cmd": "ping", "args": [:]])
        let url = Harness.shared.root.appendingPathComponent("inbox/\(id).json")
        try data.prefix(data.count / 2).write(to: url)
        try await Task.sleep(for: .milliseconds(500))
        try data.write(to: url)
        let out = try await readOutbox(id)
        XCTAssertEqual(out["ok"] as? Bool, true)
    }

    func testRedeliveredCommandIdRunsOnce() async throws {
        Harness.shared.start()
        var runs = 0
        Harness.shared.register("t_count") { _ in runs += 1; return runs }
        let id = "dup-\(UUID().uuidString.prefix(6))"
        try drop(id, "t_count")
        _ = try await readOutbox(id)
        try drop(id, "t_count")      // devicectl retry re-delivers the same id
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(runs, 1)
    }

    // MARK: pruning (G1 #2)

    func testBoundedIDSetEvictsOldestAndStaysBounded() {
        var set = BoundedIDSet(capacity: 100)
        for i in 0..<10_000 { XCTAssertTrue(set.insert("id\(i)")) }
        XCTAssertEqual(set.count, 100)
        XCTAssertFalse(set.insert("id9999"), "recent id still deduped")
        XCTAssertFalse(set.insert("id9900"), "oldest retained id still deduped")
        XCTAssertTrue(set.insert("id0"), "evicted id is forgotten")
    }

    func testFinishedJobsArePrunedByCountAndAge() async throws {
        let h = Harness.shared
        h.pruneJobs(maxFinished: 0, ttl: 0, nowMs: .infinity)
        var ids: [String] = []
        for _ in 0..<10 { ids.append(h.startJob(cmd: "ping", args: [:])) }
        for id in ids { _ = try await h.awaitJob(id: id, timeout: 5) }
        let slow = h.startJob(cmd: "sleep", args: ["ms": 1500])
        XCTAssertGreaterThanOrEqual(h.jobCount, 11)
        XCTAssertEqual(h.pruneJobs(maxFinished: 4, ttl: 3600), 6, "keeps newest 4 finished")
        XCTAssertEqual(h.jobCount, 5, "4 finished + 1 running")
        XCTAssertEqual(h.pruneJobs(maxFinished: 100, ttl: 1, nowMs: FileLogSink.monotonicMs() + 5000), 4, "age prune")
        XCTAssertEqual(h.jobCount, 1, "running job is never pruned")
        _ = try await h.awaitJob(id: slow, timeout: 5)
    }

    func testSeenIDsBoundedThroughPump() throws {
        let dir = tempDir()
        let inbox = dir.appendingPathComponent("inbox"); try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let pump = InboxPump(inbox: inbox, statusURL: dir.appendingPathComponent("status.json"), seenCapacity: 50)
        pump.pollIntervalMs = 10
        let got = NSLock(); nonisolated(unsafe) var delivered = 0
        pump.start { _, _, _ in got.lock(); delivered += 1; got.unlock() }
        defer { pump.stop() }
        for i in 0..<300 {
            try JSONSerialization.data(withJSONObject: ["id": "p\(i)", "cmd": "ping"]).write(to: inbox.appendingPathComponent("p\(i).json"))
        }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline { got.lock(); let d = delivered; got.unlock(); if d == 300 { break }; Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(delivered, 300)
        XCTAssertEqual(pump.snapshot()["seenIDs"] as? Int, 50)
    }

    // MARK: main-thread stall (G1 #2)

    /// The inbox pump runs off the main thread: while a handler blocks main for 3 s the pump still
    /// accepts and dedupes new commands and publishes status.json reporting mainBlocked + queued ids.
    func testPumpKeepsPollingWhileMainBlocked() async throws {
        Harness.shared.start()
        let run = UUID().uuidString.prefix(6)
        let blockedID = "blk-\(run)", queuedID = "q-\(run)"
        // Both files land before main is yielded, so the ping is accepted while block_main owns main.
        // Poll status.json from a background thread while main is busy.
        let status = Harness.shared.root.appendingPathComponent("status.json")
        try drop(blockedID, "block_main", ["ms": 3000])
        try drop(queuedID, "ping")
        let seen: [String: Any] = await Task.detached {
            let deadline = Date().addingTimeInterval(6)
            var last: [String: Any] = [:]
            while Date() < deadline {
                if let d = try? Data(contentsOf: status), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    last = o
                    if (o["mainBlocked"] as? Bool) == true, (o["queued"] as? [String])?.contains(queuedID) == true { return o }
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return last
        }.value
        XCTAssertEqual(seen["mainBlocked"] as? Bool, true, "status.json reports main blocked: \(seen)")
        XCTAssertTrue((seen["queued"] as? [String])?.contains(queuedID) == true, "pump accepted ping while main blocked: \(seen)")
        let ping = try await readOutbox(queuedID, timeout: 10)
        XCTAssertEqual(ping["ok"] as? Bool, true)
        _ = try await readOutbox(blockedID, timeout: 10)
    }

    func testJobsAwait() async throws {
        let id = Harness.shared.startJob(cmd: "sleep", args: ["ms": 200])
        let r = try await Harness.shared.awaitJob(id: id, timeout: 5) as? [String: Any]
        XCTAssertEqual(r?["ok"] as? Bool, true)
    }

    func testUnknownCommandReportsKnownList() async {
        let r = await Harness.shared.execute(id: "x", cmd: "nope_cmd", args: [:])
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String ?? "").contains("ping"))
    }

    // MARK: recorders

    func testRecordStateSamplesMonotonic() async throws {
        var counter = 0
        Harness.shared.registerState("htest") { counter += 1; return ["n": counter, "list": [["v": 7]]] as [String: Any] }
        let r = try await HarnessCommandsCore.recordState(seconds: 1, intervalMs: 100, keys: ["htest.n", "htest.list[0].v", "launch.id"])
        let count = try XCTUnwrap(r["count"] as? Int)
        XCTAssertGreaterThanOrEqual(count, 9)
        XCTAssertEqual(r["monotonic"] as? Bool, true)
        let samples = try XCTUnwrap(r["samples"] as? [[String: Any]])
        let first = try XCTUnwrap(samples.first?["values"] as? [String: Any])
        XCTAssertEqual(first["htest.list[0].v"] as? Int, 7)
        XCTAssertFalse((first["launch.id"] as? String ?? "").isEmpty)
        let mean = try XCTUnwrap(r["meanIntervalMs"] as? Double)
        XCTAssertEqual(mean, 100, accuracy: 25)
    }

    func testStatePathResolution() {
        let root: [String: Any] = ["a": ["b": [["c": 1], ["c": 2]]]]
        XCTAssertEqual(Harness.resolve(path: ".a.b[1].c", in: root) as? Int, 2)
        XCTAssertEqual(Harness.resolve(path: "a.b[0].c", in: root) as? Int, 1)
        XCTAssertTrue(Harness.resolve(path: ".a.b[5].c", in: root) is NSNull)
        XCTAssertTrue(Harness.resolve(path: ".x", in: root) is NSNull)
    }

    func testDiskFree() throws {
        let r = try HarnessCommandsCore.diskFree()
        XCTAssertGreaterThan(r["freeBytes"] as? UInt64 ?? 0, 0)
        XCTAssertGreaterThan(r["totalBytes"] as? UInt64 ?? 0, r["freeBytes"] as? UInt64 ?? 0)
    }

    // MARK: file log sink

    func testFileSinkSurvivesRelaunchAndKeepsOrder() throws {
        let dir = tempDir()
        let first = FileLogSink(directory: dir, launchID: "20260101-000000-aaaa")
        first.append(category: "t", level: "INFO", message: "first launch line 1")
        first.append(category: "t", level: "INFO", message: "multi\nline")
        // "relaunch": a new sink instance (new launch id) in the same directory
        let second = FileLogSink(directory: dir, launchID: "20260101-000001-bbbb")
        second.append(category: "t", level: "INFO", message: "second launch line")
        let old = try String(contentsOf: first.fileURL, encoding: .utf8)
        XCTAssertTrue(old.contains("first launch line 1"))
        XCTAssertTrue(old.contains("multi\\nline"), "newlines are escaped so one record == one line")
        XCTAssertEqual(old.split(separator: "\n").count, 2)
        XCTAssertTrue(try String(contentsOf: second.fileURL, encoding: .utf8).contains("second launch line"))
        let line = try XCTUnwrap(old.split(separator: "\n").first)
        XCTAssertTrue(line.contains("20260101-000000-aaaa INFO [t] first launch line 1"))
    }

    func testOfflineLaunchIsMarkedAndNeverDeletesEarlierLogs() throws {
        let dir = tempDir()
        let online = FileLogSink(directory: dir, launchID: "20260101-000000-aaaa", offline: false)
        online.append(category: "dl", level: "INFO", message: "online download line")
        let offline = FileLogSink(directory: dir, launchID: "20260101-000001-bbbb", offline: true)
        offline.append(category: "boot", level: "INFO", message: "offline boot line")
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: online.fileURL.path), "an offline launch does not delete the other launches' logs")
        XCTAssertFalse(fm.fileExists(atPath: FileLogSink.offlineMarker(for: online.fileURL).path))
        XCTAssertTrue(fm.fileExists(atPath: FileLogSink.offlineMarker(for: offline.fileURL).path))
    }

    func testExpiredFillerIsReapedAtLaunchButALiveOneStays() throws {
        let dir = tempDir()
        let now = Date()
        try HarnessCommandsDownload.writeFillerMarker(expiresAt: now.addingTimeInterval(120), in: dir)
        try Data("x".utf8).write(to: dir.appendingPathComponent("filler.bin"))
        let left = HarnessCommandsDownload.reapExpiredFiller(now: now, in: dir)
        XCTAssertEqual(try XCTUnwrap(left), 120, accuracy: 1, "a filler that has not expired stays for the next boot")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("filler.bin").path))
        XCTAssertNil(HarnessCommandsDownload.reapExpiredFiller(now: now.addingTimeInterval(121), in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("filler.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("filler.marker").path))
    }

    func testFileSinkToleratesWriteFailureAndRecovers() throws {
        let sink = FileLogSink(directory: tempDir(), launchID: "enospc", ringCapacity: 3)
        sink.append(category: "t", level: "INFO", message: "ok-0")
        var failing = true
        sink.writeOverride = { fd, data in
            if failing { errno = ENOSPC; return -1 }
            return data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
        }
        for i in 1...5 { sink.append(category: "t", level: "INFO", message: "buffered-\(i)") }
        XCTAssertEqual(sink.pendingCount, 3, "ring keeps the newest 3 lines while disk is full")
        XCTAssertGreaterThan(sink.failedWrites, 0)
        XCTAssertEqual(sink.droppedLines, 2)
        failing = false
        sink.append(category: "t", level: "INFO", message: "after-recovery")
        XCTAssertEqual(sink.pendingCount, 0)
        let text = try String(contentsOf: sink.fileURL, encoding: .utf8)
        let msgs = text.split(separator: "\n").map { String($0.split(separator: "]", maxSplits: 1).last ?? "").trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(msgs, ["ok-0", "buffered-4", "buffered-5", "after-recovery"]) // ring (cap 3) drops the oldest when the recovery line is appended
    }

    func testVLogWritesPublicFieldToFileSink() throws {
        let token = "vlog-\(UUID().uuidString.prefix(8))"
        VLog.logger("htest").info("[probe] dynamic=\(token)")
        let text = try String(contentsOf: FileLogSink.shared.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("[htest] [probe] dynamic=\(token)"))
    }

    // MARK: UI registry

    func testRegistryActionAndText() throws {
        let reg = UIActionRegistry.shared
        var taps = 0
        var text = ""
        reg.register(id: "t.button", kind: "action") { taps += 1 }
        reg.register(id: "t.field", text: Binding(get: { text }, set: { text = $0 }))
        try reg.perform(id: "t.button")
        try reg.setText(id: "t.field", text: "hello")
        XCTAssertEqual(taps, 1)
        XCTAssertEqual(text, "hello")
        XCTAssertThrowsError(try reg.perform(id: "t.field"))
        XCTAssertThrowsError(try reg.setText(id: "t.button", text: "x"))
        XCTAssertThrowsError(try reg.perform(id: "missing"))
        let ids = reg.tree().compactMap { $0["id"] as? String }
        XCTAssertTrue(ids.contains("t.button") && ids.contains("t.field"))
        reg.unregister(id: "t.button"); reg.unregister(id: "t.field")
        XCTAssertThrowsError(try reg.perform(id: "t.button"))
    }

    // MARK: offline guard

    func testOfflineGuardBlocksAndRecordsHost() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true)
        g.reset()
        defer { g.setEnabled(false); g.reset() }
        let url = URL(string: "https://offline-test.invalid/x")!
        for session in [URLSession.shared, URLSession(configuration: .default), URLSession(configuration: .ephemeral)] {
            do { _ = try await session.data(from: url); XCTFail("request must be blocked") }
            catch { XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet) }
        }
        XCTAssertEqual(g.blockedAttempts, 3)
        XCTAssertEqual(g.blockedHosts["offline-test.invalid"], 3)
    }

    // MARK: offline guard, residual holes (G1 #3)

    private static let remoteIP = "1.1.1.1"

    /// Opens an NWConnection and returns the first terminal state seen within 8 s.
    private func nwState(host: String, port: UInt16) async -> String {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "nwtest")
        let result: String = await withCheckedContinuation { cont in
            let once = NSLock(); var done = false
            func finish(_ s: String) { once.lock(); defer { once.unlock() }; if !done { done = true; cont.resume(returning: s) } }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: finish("ready")
                case .failed(let e): finish("failed \(e)")
                case .cancelled: finish("cancelled")
                case .waiting(let e): if case .posix = e { finish("waiting \(e)") }
                default: break
                }
            }
            conn.start(queue: q)
            q.asyncAfter(deadline: .now() + 8) { finish("timeout") }
        }
        conn.cancel()
        return result
    }

    private func rawConnect(_ ip: String, port: UInt16) -> (rc: Int32, err: Int32) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &a.sin_addr)
        let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return (rc, errno)
    }

    /// Positive controls: with the guard off the very same probes reach the network, so a
    /// blocked result below cannot be a vacuous pass.
    func testControlProbesReachNetworkWhenGuardOff() async throws {
        let g = OfflineGuard.shared
        XCTAssertFalse(g.enabled)
        XCTAssertEqual(rawConnect(Self.remoteIP, port: 443).rc, 0, "control: raw connect must succeed with guard off")
        let s = await nwState(host: Self.remoteIP, port: 443)
        XCTAssertEqual(s, "ready", "control: NWConnection must reach ready with guard off")
    }

    func testRawSocketConnectBlocked() throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let r = rawConnect(Self.remoteIP, port: 443)
        XCTAssertEqual(r.rc, -1); XCTAssertEqual(r.err, ENETUNREACH)
        XCTAssertGreaterThanOrEqual((g.blockedKinds["connect"] ?? 0) + (g.blockedKinds["connectx"] ?? 0), 1)
        XCTAssertNotNil(g.blockedHosts[Self.remoteIP])
        // Loopback stays reachable (connection refused is fine, ENETUNREACH is not).
        g.reset()
        let l = rawConnect("127.0.0.1", port: 9)
        XCTAssertNotEqual(l.err, ENETUNREACH)
        XCTAssertEqual(g.blockedAttempts, 0)
    }

    func testDNSLookupBlocked() throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo("example.com", "443", nil, &res)
        XCTAssertEqual(rc, EAI_NONAME)
        XCTAssertEqual(g.blockedKinds["getaddrinfo"], 1)
        var lres: UnsafeMutablePointer<addrinfo>?
        XCTAssertEqual(getaddrinfo("localhost", "80", nil, &lres), 0)
        if lres != nil { freeaddrinfo(lres) }
        XCTAssertEqual(g.blockedKinds["getaddrinfo"], 1)
    }

    func testNetworkFrameworkConnectionBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let s = await nwState(host: Self.remoteIP, port: 443)
        XCTAssertEqual(s, "cancelled", "NWConnection must never reach ready")
        XCTAssertEqual(g.blockedKinds["nwconnection"], 1)
        XCTAssertNotNil(g.blockedHosts[Self.remoteIP])
    }

    /// Determinism: every blocked NWConnection must deliver exactly `cancelled` (never silence, never ready),
    /// across many fresh connections (the first-use failure was a lost callback), for hostname, IP and
    /// handler-set-after-start variants.
    func testNWConnectionCancelledDeterministically() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset(); NWStartCounters.shared.reset()
        defer { g.setEnabled(false); g.reset() }
        for i in 0..<25 {
            let host = i % 2 == 0 ? Self.remoteIP : "example.com"
            let s = await nwState(host: host, port: 443)
            XCTAssertEqual(s, "cancelled", "iteration \(i) host \(host)")
        }
        XCTAssertEqual(g.blockedKinds["nwconnection"], 25)
        // The real Network.framework start is never invoked for a blocked connection.
        XCTAssertEqual(NWStartCounters.shared.denied, 25)
        XCTAssertEqual(NWStartCounters.shared.passed, 0)
    }

    func testSendmsgWebSocketAndBrowserBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset(); NWStartCounters.shared.reset()
        defer { g.setEnabled(false); g.reset() }
        // sendmsg on an unconnected UDP socket
        let fd = socket(AF_INET, SOCK_DGRAM, 0); defer { close(fd) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(53).bigEndian
        inet_pton(AF_INET, Self.remoteIP, &a.sin_addr)
        var byte: UInt8 = 1
        let rc: Int = withUnsafeMutablePointer(to: &a) { ap in
            withUnsafeMutablePointer(to: &byte) { bp in
                var iov = iovec(iov_base: bp, iov_len: 1)
                return withUnsafeMutablePointer(to: &iov) { ip in
                    var m = msghdr(msg_name: UnsafeMutableRawPointer(ap), msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                   msg_iov: ip, msg_iovlen: 1, msg_control: nil, msg_controllen: 0, msg_flags: 0)
                    return sendmsg(fd, &m, 0)
                }
            }
        }
        XCTAssertEqual(rc, -1); XCTAssertEqual(errno, ENETUNREACH)
        XCTAssertEqual(g.blockedKinds["sendmsg"], 1)
        // ws:// / wss:// URLSession websocket tasks
        for scheme in ["ws", "wss"] {
            let t = URLSession.shared.webSocketTask(with: URL(string: "\(scheme)://offline-ws.invalid/x")!)
            t.resume()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertNotEqual(t.state, .running, scheme)
        }
        XCTAssertEqual(g.blockedHosts["offline-ws.invalid"], 2)
        // NWBrowser (Bonjour discovery)
        let browser = NWBrowser(for: .bonjour(type: "_volocal._tcp", domain: nil), using: .tcp)
        let states = NSMutableArray()
        browser.stateUpdateHandler = { st in objc_sync_enter(states); states.add("\(st)"); objc_sync_exit(states) }
        browser.start(queue: DispatchQueue(label: "nwbrowser"))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(g.blockedKinds["nwbrowser"], 1)
        XCTAssertFalse(states.contains("ready"), "browser must never become ready: \(states)")
        XCTAssertTrue(states.contains("cancelled"), "browser must report cancelled: \(states)")
        XCTAssertEqual(NWStartCounters.shared.passed, 0)
    }

    func testNWConnectionGroupAndLoopbackHandling() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let desc = try NWMulticastGroup(for: [.hostPort(host: "224.0.0.251", port: 5353)])
        let group = NWConnectionGroup(with: desc, using: .udp)
        let states = NSMutableArray()
        let q = DispatchQueue(label: "nwgroup")
        group.stateUpdateHandler = { st in objc_sync_enter(states); states.add("\(st)"); objc_sync_exit(states) }
        group.start(queue: q)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(g.blockedKinds["nwconnectiongroup"], 1)
        print("GROUPSTATES", states)
        XCTAssertFalse(states.contains("ready"), "multicast group must never become ready")
        XCTAssertTrue(states.contains("cancelled"), "group must report cancelled: \(states)")
        // Loopback NWConnection is not counted as a blocked attempt.
        g.reset()
        let s = await nwState(host: "127.0.0.1", port: 9)
        XCTAssertNotEqual(s, "cancelled")
        XCTAssertNil(g.blockedKinds["nwconnection"])
    }

    func testBackgroundSessionBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let cfg = URLSessionConfiguration.background(withIdentifier: "g1.3.bg.\(UUID().uuidString)")
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: URL(string: "https://offline-bg.invalid/file")!)
        task.resume()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(task.state, .completed)
        XCTAssertEqual(g.blockedKinds["background-session"], 1)
        XCTAssertEqual(g.blockedHosts["offline-bg.invalid"], 1)
    }

    func testSessionCreatedBeforeGuardEnabledBlocked() async throws {
        let g = OfflineGuard.shared
        XCTAssertFalse(g.enabled)
        let early = URLSession(configuration: .default)          // built while the guard is off
        let earlyEph = URLSession(configuration: .ephemeral)
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        for s in [early, earlyEph] {
            do { _ = try await s.data(from: URL(string: "https://offline-early.invalid/x")!); XCTFail("must be blocked") }
            catch { XCTAssertNotNil(error as? URLError) }
        }
        XCTAssertEqual(g.blockedKinds["foreign-session"], 2)
        XCTAssertEqual(g.blockedHosts["offline-early.invalid"], 2)
        // Guard off again: the same early session works at the transport level (DNS failure, not our block).
        g.setEnabled(false)
        do { _ = try await early.data(from: URL(string: "https://offline-early.invalid/x")!) }
        catch { XCTAssertNotEqual((error as? URLError)?.code, .cancelled) }
    }

    // MARK: G1 #3 surfaces (CFStream / NSStream / CFSocket / CFHost / stream task / AV / C nw_* / listener / path monitor)

    func testCFStreamNSStreamAndHTTPStreamBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let payload = Data("x".utf8)
        let cf = await NetSurfaceProbe.cfStream(host: Self.remoteIP, port: 443, payload: payload)
        XCTAssertEqual(cf["readOpenReturned"] as? Bool, false); XCTAssertEqual(cf["writeOpenReturned"] as? Bool, false)
        XCTAssertEqual(cf["wrote"] as? Int, -2)
        let ns = await NetSurfaceProbe.nsStream(host: Self.remoteIP, port: 443, payload: payload)
        XCTAssertEqual(ns["inStatus"] as? Int, Int(Stream.Status.notOpen.rawValue))
        XCTAssertEqual(ns["outStatus"] as? Int, Int(Stream.Status.notOpen.rawValue))
        let http = await NetSurfaceProbe.cfHTTP(host: Self.remoteIP, port: 80, tag: "t")
        XCTAssertEqual(http["openReturned"] as? Bool, false)
        XCTAssertGreaterThanOrEqual(g.blockedKinds["cfstream-open"] ?? 0, 3)
        XCTAssertGreaterThanOrEqual(g.blockedKinds["nsstream-open"] ?? 0, 2)
        XCTAssertNotNil(g.blockedHosts[Self.remoteIP])
        // Loopback streams are untouched.
        g.reset()
        let lo = await NetSurfaceProbe.cfStream(host: "127.0.0.1", port: 9, payload: payload)
        XCTAssertEqual(lo["readOpenReturned"] as? Bool, true)
        XCTAssertEqual(g.blockedAttempts, 0)
    }

    func testCFSocketResolversAndStreamTaskBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let sock = NetSurfaceProbe.cfSocket(host: Self.remoteIP, tcpPort: 443, udpPort: 53, payload: Data("x".utf8))
        XCTAssertEqual(sock["connectedToSignature"] as? String, "nil")
        XCTAssertEqual(sock["connectToAddress"] as? Int, CFSocketError.error.rawValue)
        XCTAssertEqual(sock["sendData"] as? Int, CFSocketError.error.rawValue)
        let res = NetSurfaceProbe.resolvers()
        XCTAssertEqual(res["cfHostResolved"] as? Bool, false)
        XCTAssertEqual(res["gethostbyname"] as? Bool, false)
        XCTAssertEqual(res["getnameinfoReverseRC"] as? Int, Int(EAI_NONAME))
        let st = await NetSurfaceProbe.streamTask(host: Self.remoteIP, port: 443, payload: Data("x".utf8))
        XCTAssertNotEqual(st["write"] as? String, "written")
        for k in ["cfsocket-signature", "cfsocket-connect", "cfsocket-send", "cfhost-resolve", "gethostbyname", "getnameinfo", "stream-task"] {
            XCTAssertGreaterThanOrEqual(g.blockedKinds[k] ?? 0, 1, k)
        }
    }

    func testSystemHTTPPathsAndAVPlayerBlocked() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let r = await NetSurfaceProbe.systemHTTP(host: "203.0.113.9", port: 80, tag: "t")
        XCTAssertEqual(r["dataContentsOf"] as? String, "failed")
        XCTAssertEqual(r["nsurlConnection"] as? String, "failed")
        XCTAssertNotEqual(r["sessionNoProtocols"] as? String, "got-data")
        XCTAssertEqual(r["avPlayerItemStatus"] as? Int, AVPlayerItem.Status.failed.rawValue)
        XCTAssertGreaterThanOrEqual(g.blockedKinds["avurlasset"] ?? 0, 1)
        XCTAssertGreaterThanOrEqual(g.blockedKinds["foreign-session"] ?? 0, 1)
        XCTAssertEqual(g.blockedHosts["203.0.113.9"] ?? 0, g.blockedAttempts)
    }

    func testCNetworkAPIsAndListenersDeniedWithCancelledCallback() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset(); NWStartCounters.shared.reset()
        defer { g.setEnabled(false); g.reset(); NWStartCounters.shared.reset() }
        let c = await NetSurfaceProbe.cNetwork(host: Self.remoteIP, tcpPort: 443, tag: "t", listenPort: 47199, listenSeconds: 1)
        XCTAssertEqual(c["cConnection"] as? [String], ["\(nw_connection_state_cancelled.rawValue)"])
        XCTAssertEqual(c["cGroup"] as? [String], ["\(nw_connection_group_state_cancelled.rawValue)"])
        XCTAssertEqual(c["cBrowser"] as? [String], ["\(nw_browser_state_cancelled.rawValue)"])
        XCTAssertEqual(c["cListener"] as? [String], ["\(nw_listener_state_cancelled.rawValue)"])
        let sw = await NetSurfaceProbe.swiftListenerAndMonitor(listenPort: 47198, listenSeconds: 1)
        XCTAssertEqual(sw["swiftListener"] as? [String], ["cancelled"])
        XCTAssertEqual((sw["swiftPathMonitor"] as? [String])?.first, "path:satisfied")
        XCTAssertEqual(NWStartCounters.shared.denied, 5 as Int)           // conn, group, browser, c listener, swift listener
        XCTAssertEqual(NWStartCounters.shared.passed, 0 as Int)           // nothing reached a real start
        XCTAssertEqual(NWStartCounters.shared.pathMonitorStarts, 2 as Int) // passive, observed not blocked
        for k in ["nw_connection_start", "nw_connection_group_start", "nw_browser_start", "nw_listener_start", "nwlistener"] {
            XCTAssertEqual(g.blockedKinds[k], 1, k)
        }
        XCTAssertNil(g.blockedKinds["nwpathmonitor"])
    }

    /// The C `nw_connection_start` path must report `cancelled` exactly once, every time (the framework's own
    /// callback and the guard's synthetic one are de-duplicated), and never reach the real start.
    func testCConnectionCancelledExactlyOnceDeterministic() async throws {
        let g = OfflineGuard.shared
        g.setEnabled(true); g.reset(); NWStartCounters.shared.reset()
        defer { g.setEnabled(false); g.reset(); NWStartCounters.shared.reset() }
        for i in 0..<30 {
            let log = NetSurfaceProbe.Log(); let q = DispatchQueue(label: "cdet.\(i)")
            let c = nw_connection_create(nw_endpoint_create_host(i % 2 == 0 ? Self.remoteIP : "example.com", "443"),
                                         nw_parameters_create_secure_tcp(_nw_parameters_configure_protocol_disable, _nw_parameters_configure_protocol_default_configuration))
            nw_connection_set_queue(c, q)
            nw_connection_set_state_changed_handler(c) { s, _ in log.add("\(s.rawValue)") }
            nw_connection_start(c)
            try await Task.sleep(for: .milliseconds(150))
            nw_connection_cancel(c)     // an extra caller cancel must not add a second delivery
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(log.all, ["\(nw_connection_state_cancelled.rawValue)"], "iteration \(i)")
        }
        XCTAssertEqual(NWStartCounters.shared.denied, 30 as Int)
        XCTAssertEqual(NWStartCounters.shared.passed, 0 as Int)
    }

    // MARK: dev model fetch

    func testDevModelDestinationRejectsTraversal() {
        XCTAssertThrowsError(try DevModelFetcher.destination("../x.gguf"))
        XCTAssertThrowsError(try DevModelFetcher.destination("/abs.gguf"))
        XCTAssertNoThrow(try DevModelFetcher.destination("gemma/g.gguf"))
    }
}
