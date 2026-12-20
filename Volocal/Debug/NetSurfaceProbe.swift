#if DEBUG
import AVFoundation
import CFNetwork
import Foundation
import Network

/// G1 #3: fires every remaining egress surface (CFStream, NSStream, CFHTTP stream, CFSocket, CFHost,
/// gethostbyname, URLSession stream task, Data(contentsOf:), NSURLConnection, AVPlayer, the C `nw_*`
/// APIs, NWListener / nw_listener, NWPathMonitor) at `host`. Used by the `net_surface_probe` harness command
/// (Mac-side listener observes what actually arrives) and by the on-device unit tests.
enum NetSurfaceProbe {
    final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    static func sockaddrData(_ host: String, _ port: Int) -> CFData {
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian; inet_pton(AF_INET, host, &a.sin_addr)
        return withUnsafeBytes(of: &a) { Data($0) as CFData }
    }

    static func cfStream(host: String, port: Int, payload: Data) async -> [String: Any] {
        var r: Unmanaged<CFReadStream>?, w: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocketToHost(nil, host as CFString, UInt32(port), &r, &w)
        guard let rs = r?.takeRetainedValue(), let ws = w?.takeRetainedValue() else { return ["created": false] }
        let rOpen = CFReadStreamOpen(rs), wOpen = CFWriteStreamOpen(ws)
        try? await Task.sleep(for: .milliseconds(1200))
        var wrote = -2
        if CFWriteStreamGetStatus(ws) == .open { wrote = payload.withUnsafeBytes { CFWriteStreamWrite(ws, $0.bindMemory(to: UInt8.self).baseAddress, payload.count) } }
        let st = ["readStatus": CFReadStreamGetStatus(rs).rawValue, "writeStatus": CFWriteStreamGetStatus(ws).rawValue]
        CFReadStreamClose(rs); CFWriteStreamClose(ws)
        return ["created": true, "readOpenReturned": rOpen, "writeOpenReturned": wOpen, "wrote": wrote] .merging(st) { a, _ in a }
    }

    /// Bridged CF streams used through the Foundation `InputStream`/`OutputStream` API (`open()`).
    static func nsStream(host: String, port: Int, payload: Data) async -> [String: Any] {
        var r: Unmanaged<CFReadStream>?, w: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocketToHost(nil, host as CFString, UInt32(port), &r, &w)
        guard let i = r?.takeRetainedValue() as InputStream?, let o = w?.takeRetainedValue() as OutputStream? else { return ["created": false] }
        i.open(); o.open()
        try? await Task.sleep(for: .milliseconds(1200))
        var wrote = -2
        if o.streamStatus == .open { wrote = payload.withUnsafeBytes { o.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: payload.count) } }
        let out: [String: Any] = ["created": true, "inStatus": Int(i.streamStatus.rawValue), "outStatus": Int(o.streamStatus.rawValue), "wrote": wrote]
        i.close(); o.close()
        return out
    }

    static func cfHTTP(host: String, port: Int, tag: String) async -> [String: Any] {
        let url = URL(string: "http://\(host):\(port)/cfhttp-\(tag)")! as CFURL
        let msg = CFHTTPMessageCreateRequest(nil, "GET" as CFString, url, kCFHTTPVersion1_1).takeRetainedValue()
        let rs = CFReadStreamCreateForHTTPRequest(nil, msg).takeRetainedValue()
        let opened = CFReadStreamOpen(rs)
        try? await Task.sleep(for: .milliseconds(1500))
        let st = CFReadStreamGetStatus(rs).rawValue
        CFReadStreamClose(rs)
        return ["openReturned": opened, "status": st]
    }

    static func cfSocket(host: String, tcpPort: Int, udpPort: Int, payload: Data) -> [String: Any] {
        var out: [String: Any] = [:]
        var sig = CFSocketSignature(protocolFamily: PF_INET, socketType: SOCK_STREAM, protocol: IPPROTO_TCP, address: Unmanaged.passRetained(sockaddrData(host, tcpPort)))
        let s1 = CFSocketCreateConnectedToSocketSignature(nil, &sig, 0, nil, nil, 2)
        out["connectedToSignature"] = s1 != nil ? "socket" : "nil"
        if let s1 { CFSocketInvalidate(s1) }
        let s2 = CFSocketCreate(nil, PF_INET, SOCK_STREAM, IPPROTO_TCP, 0, nil, nil)
        if let s2 {
            out["connectToAddress"] = CFSocketConnectToAddress(s2, sockaddrData(host, tcpPort), 2).rawValue
            CFSocketInvalidate(s2)
        }
        let s3 = CFSocketCreate(nil, PF_INET, SOCK_DGRAM, IPPROTO_UDP, 0, nil, nil)
        if let s3 {
            out["sendData"] = CFSocketSendData(s3, sockaddrData(host, udpPort), payload as CFData, 2).rawValue
            CFSocketInvalidate(s3)
        }
        return out
    }

    static func resolvers() -> [String: Any] {
        var out: [String: Any] = [:]
        let h = CFHostCreateWithName(nil, "example.com" as CFString).takeRetainedValue()
        var err = CFStreamError()
        out["cfHostResolved"] = CFHostStartInfoResolution(h, .addresses, &err)
        out["gethostbyname"] = gethostbyname("example.com") != nil
        var sa = sockaddr_in(); sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); sa.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "8.8.8.8", &sa.sin_addr)
        var buf = [CChar](repeating: 0, count: 256)
        let rc = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &buf, 256, nil, 0, NI_NAMEREQD) } }
        out["getnameinfoReverseRC"] = Int(rc)
        return out
    }

    static func streamTask(host: String, port: Int, payload: Data) async -> [String: Any] {
        let session = URLSession(configuration: .default)
        let t = session.streamTask(withHostName: host, port: port)
        t.resume()
        let err: String = await withCheckedContinuation { c in t.write(payload, timeout: 3) { e in c.resume(returning: e.map { "error \(($0 as NSError).code)" } ?? "written") } }
        let state = t.state.rawValue
        t.cancel(); session.invalidateAndCancel()
        return ["write": err, "taskState": state]
    }

    static func systemHTTP(host: String, port: Int, tag: String) async -> [String: Any] {
        var out: [String: Any] = [:]
        out["dataContentsOf"] = ((try? Data(contentsOf: URL(string: "http://\(host):\(port)/dco-\(tag)")!)) != nil) ? "got-data" : "failed"
        var resp: URLResponse?
        var req = URLRequest(url: URL(string: "http://\(host):\(port)/nsurlconn-\(tag)")!); req.timeoutInterval = 3
        let d = try? NSURLConnection.sendSynchronousRequest(req, returning: &resp)
        out["nsurlConnection"] = d != nil ? "got-data" : "failed"
        let cfg = URLSessionConfiguration.default
        cfg.protocolClasses = []                         // a session that tries to drop the blocking protocol
        let s = URLSession(configuration: cfg)
        var r2 = URLRequest(url: URL(string: "http://\(host):\(port)/noproto-\(tag)")!); r2.timeoutInterval = 3
        do { _ = try await s.data(for: r2); out["sessionNoProtocols"] = "got-data" } catch { out["sessionNoProtocols"] = "error \((error as NSError).code)" }
        s.invalidateAndCancel()
        // AVFoundation loads media out of process (mediaserverd): must be refused before it is issued.
        let asset = AVURLAsset(url: URL(string: "http://\(host):\(port)/av-\(tag).mp4")!)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        try? await Task.sleep(for: .seconds(3))
        out["avPlayerItemStatus"] = item.status.rawValue   // 0 unknown, 1 ready, 2 failed
        out["avPlayerError"] = item.error.map { ($0 as NSError).code } ?? 0
        player.pause()
        return out
    }

    /// The C `nw_*` APIs, called directly (they resolve through the app image's stubs).
    static func cNetwork(host: String, tcpPort: Int, tag: String, listenPort: Int, listenSeconds: Double) async -> [String: Any] {
        var out: [String: Any] = [:]
        func run(_ label: String, wait: Double, _ body: (Log, DispatchQueue) -> (() -> Void)) async {
            let log = Log(); let q = DispatchQueue(label: "c.\(label)")
            let cancel = body(log, q)
            try? await Task.sleep(for: .seconds(wait))
            cancel()
            out[label] = log.all
        }
        let payload = Data("VLEGRESS:\(tag)".utf8)
        await run("cConnection", wait: 3) { log, q in
            let ep = nw_endpoint_create_host(host, String(tcpPort))
            let c = nw_connection_create(ep, nw_parameters_create_secure_tcp(_nw_parameters_configure_protocol_disable, _nw_parameters_configure_protocol_default_configuration))
            nw_connection_set_queue(c, q)
            nw_connection_set_state_changed_handler(c) { s, _ in
                log.add("\(s.rawValue)")
                if s == nw_connection_state_ready {
                    payload.withUnsafeBytes { b in
                        nw_connection_send(c, DispatchData(bytes: b) as __DispatchData, _nw_content_context_default_message, true, { _ in })
                    }
                }
            }
            nw_connection_start(c)
            return { nw_connection_cancel(c) }
        }
        await run("cGroup", wait: 3) { log, q in
            let d = nw_group_descriptor_create_multicast(nw_endpoint_create_host("224.0.0.251", "5353"))
            let g = nw_connection_group_create(d, nw_parameters_create_secure_udp(_nw_parameters_configure_protocol_disable, _nw_parameters_configure_protocol_default_configuration))
            nw_connection_group_set_queue(g, q)
            nw_connection_group_set_state_changed_handler(g) { s, _ in log.add("\(s.rawValue)") }
            nw_connection_group_start(g)
            return { nw_connection_group_cancel(g) }
        }
        await run("cBrowser", wait: 3) { log, q in
            let d = nw_browse_descriptor_create_bonjour_service("_vlc\(tag)._tcp", nil)
            let b = nw_browser_create(d, nw_parameters_create_secure_tcp(_nw_parameters_configure_protocol_disable, _nw_parameters_configure_protocol_default_configuration))
            nw_browser_set_queue(b, q)
            nw_browser_set_state_changed_handler(b) { s, _ in log.add("\(s.rawValue)") }
            nw_browser_start(b)
            return { nw_browser_cancel(b) }
        }
        if listenPort > 0 {
            await run("cListener", wait: listenSeconds) { log, q in
                let l = nw_listener_create_with_port(String(listenPort), nw_parameters_create_secure_tcp(_nw_parameters_configure_protocol_disable, _nw_parameters_configure_protocol_default_configuration))!
                nw_listener_set_queue(l, q)
                nw_listener_set_new_connection_handler(l) { c in log.add("accepted"); nw_connection_set_queue(c, q); nw_connection_start(c); nw_connection_cancel(c) }
                nw_listener_set_state_changed_handler(l) { s, _ in log.add("\(s.rawValue)") }
                nw_listener_start(l)
                return { nw_listener_cancel(l) }
            }
        }
        await run("cPathMonitor", wait: 1) { log, q in
            let m = nw_path_monitor_create()
            nw_path_monitor_set_queue(m, q)
            nw_path_monitor_set_update_handler(m) { p in log.add("path:\(nw_path_get_status(p).rawValue)") }
            nw_path_monitor_start(m)
            return { nw_path_monitor_cancel(m) }
        }
        return out
    }

    static func swiftListenerAndMonitor(listenPort: Int, listenSeconds: Double) async -> [String: Any] {
        var out: [String: Any] = [:]
        let q = DispatchQueue(label: "swift.listener")
        if listenPort > 0, let port = NWEndpoint.Port(rawValue: UInt16(listenPort)), let l = try? NWListener(using: .tcp, on: port) {
            let log = Log()
            l.stateUpdateHandler = { log.add("\($0)") }
            l.newConnectionHandler = { c in log.add("accepted"); c.cancel() }
            l.start(queue: q)
            try? await Task.sleep(for: .seconds(listenSeconds))
            l.cancel()
            out["swiftListener"] = log.all
        }
        let mon = NWPathMonitor(); let mlog = Log()
        mon.pathUpdateHandler = { mlog.add("path:\($0.status)") }
        mon.start(queue: q)
        try? await Task.sleep(for: .seconds(1))
        mon.cancel()
        out["swiftPathMonitor"] = mlog.all
        return out
    }

    static func run(host: String, tag: String, tcpPort: Int, udpPort: Int, cListenPort: Int, swiftListenPort: Int, listenSeconds: Double, only: Set<String> = []) async -> [String: Any] {
        func want(_ k: String) -> Bool { only.isEmpty || only.contains(k) }
        let before = (NWStartCounters.shared.denied, NWStartCounters.shared.passed, NWStartCounters.shared.pathMonitorStarts)
        let payload = Data("VLEGRESS:\(tag)".utf8)
        var out: [String: Any] = [:]
        if want("cf") { out["cfStream"] = await cfStream(host: host, port: tcpPort, payload: payload) }
        if want("cf") { out["nsStream"] = await nsStream(host: host, port: tcpPort, payload: payload) }
        if want("cf") {
            out["cfHTTP"] = await cfHTTP(host: host, port: tcpPort, tag: tag)
            out["cfSocket"] = cfSocket(host: host, tcpPort: tcpPort, udpPort: udpPort, payload: payload)
            out["resolvers"] = resolvers()
            out["streamTask"] = await streamTask(host: host, port: tcpPort, payload: payload)
        }
        if want("system") { out["systemHTTP"] = await systemHTTP(host: host, port: tcpPort, tag: tag) }
        if want("c") { out.merge(await cNetwork(host: host, tcpPort: tcpPort, tag: tag, listenPort: cListenPort, listenSeconds: listenSeconds)) { a, _ in a } }
        if want("swift") { out.merge(await swiftListenerAndMonitor(listenPort: swiftListenPort, listenSeconds: listenSeconds)) { a, _ in a } }
        out["nwStartsDenied"] = NWStartCounters.shared.denied - before.0
        out["nwStartsPassed"] = NWStartCounters.shared.passed - before.1
        out["pathMonitorStarts"] = NWStartCounters.shared.pathMonitorStarts - before.2
        out["blockedKinds"] = OfflineGuard.shared.blockedKinds
        out["offline"] = OfflineGuard.shared.enabled
        return out
    }
}
#endif
