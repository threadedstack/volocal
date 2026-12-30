#if DEBUG
import AVFoundation
import CryptoKit
import Foundation
import Network
import OSLog
import UIKit
import LocalAuthentication

private let logger = VLog.logger("harness")

/// H01 commands: UI driver, recorders, lock status, disk, offline/network probes, logging probe,
/// model fetch. All timing is measured in-app with monotonic timestamps (`FileLogSink.monotonicMs`).
@MainActor
enum HarnessCommandsCore {
    private static var installed = false
    static let fetcher = DevModelFetcher()

    static func install(pipeline: VoicePipeline) {
        guard !installed else { return }
        installed = true
        let h = Harness.shared

        h.registerState("net") {
            ["offline": OfflineGuard.shared.enabled,
             "blockedAttempts": OfflineGuard.shared.blockedAttempts,
             "blockedHosts": OfflineGuard.shared.blockedHosts,
             "blockedKinds": OfflineGuard.shared.blockedKinds] as [String: Any]
        }
        h.registerState("network") {
            var d = NetworkGate.shared.json
            d["offline"] = OfflineGuard.shared.enabled
            d["blockedAttempts"] = OfflineGuard.shared.blockedAttempts
            d["blockedHosts"] = OfflineGuard.shared.blockedHosts
            d["blockedKinds"] = OfflineGuard.shared.blockedKinds
            d["pathMonitorStarts"] = NWStartCounters.shared.pathMonitorStarts
            return d
        }
        // set_network {offline?: Bool, reset?: Bool}: in-session toggle of the in-process network kill; `reset`
        // zeroes the blocked counters first. (The boot-time kill is the `-VolocalOffline 1` launch argument.)
        h.register("set_network") { args in
            if (args["reset"] as? Bool) == true { OfflineGuard.shared.reset() }
            if let off = args["offline"] as? Bool { OfflineGuard.shared.setEnabled(off) }
            return ["offline": OfflineGuard.shared.enabled, "blockedAttempts": OfflineGuard.shared.blockedAttempts]
        }
        // wipe_caches: what an OS Caches purge does (every entry of Library/Caches removed). The persistent models
        // (Documents/models, Application Support) must survive it.
        h.register("wipe_caches") { _ in
            let fm = FileManager.default
            let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            var removed: [String] = []
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                if (try? fm.removeItem(at: dir.appendingPathComponent(name))) != nil { removed.append(name) }
            }
            logger.info("[harness] wipe_caches removed=\(removed.count)")
            return ["removed": removed, "sttComplete": ModelRegistry.sttComplete(), "ttsComplete": ModelRegistry.ttsComplete()]
        }
        // hide_models {component: "stt"|"tts", hidden: Bool}: moves a speech-model folder aside (and back), to test a
        // boot with one component missing (the clear offline error, no network attempt).
        h.register("hide_models") { args in
            guard let c = args["component"] as? String, ["stt", "tts"].contains(c), let hidden = args["hidden"] as? Bool else {
                throw HarnessError("need component stt|tts and hidden bool")
            }
            let dir = c == "stt" ? ModelRegistry.sttDirectory : ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory)
            let aside = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".hidden")
            let fm = FileManager.default
            if hidden, fm.fileExists(atPath: dir.path) { try? fm.removeItem(at: aside); try fm.moveItem(at: dir, to: aside) }
            if !hidden, fm.fileExists(atPath: aside.path) { try? fm.removeItem(at: dir); try fm.moveItem(at: aside, to: dir) }
            return ["component": c, "hidden": hidden, "complete": c == "stt" ? ModelRegistry.sttComplete() : ModelRegistry.ttsComplete()]
        }
        h.registerState("ui") { ["controls": UIActionRegistry.shared.tree()] }
        h.registerState("fetch") { fetcher.snapshot() }

        // MARK: UI driver
        h.register("ui_action") { args in
            guard let id = args["id"] as? String else { throw HarnessError("missing id") }
            try UIActionRegistry.shared.perform(id: id)
            return ["id": id, "performedAtMs": FileLogSink.monotonicMs()]
        }
        h.register("ui_set_text") { args in
            guard let id = args["id"] as? String, let text = args["text"] as? String else { throw HarnessError("missing id/text") }
            try UIActionRegistry.shared.setText(id: id, text: text)
            return ["id": id, "length": text.count]
        }
        h.register("ui_tree") { _ in UIActionRegistry.shared.tree() }
        // ui_scroll_to {id}: a control in a lazy list registers only while its row is built, so the lists on screen are scrolled to their end
        // (the rows below the fold are built) until the control is registered.
        h.register("ui_scroll_to") { args in
            guard let id = args["id"] as? String else { throw HarnessError("missing id") }
            func scrollViews(_ v: UIView) -> [UIScrollView] { ((v as? UIScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrollViews) }
            var scrolls = 0
            while UIActionRegistry.shared.entries[id] == nil, scrolls < 50 {
                let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
                for sv in windows.flatMap(scrollViews) {
                    let bottom = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
                    if bottom > sv.contentOffset.y { sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: bottom), animated: false); sv.layoutIfNeeded() }
                }
                scrolls += 1
                try await Task.sleep(for: .milliseconds(20))
            }
            guard UIActionRegistry.shared.entries[id] != nil else { throw HarnessError("control '\(id)' did not appear after scrolling the lists to their end") }
            return ["id": id, "scrolls": scrolls]
        }

        // MARK: Readiness / lock
        h.register("wait_ready") { args in
            let timeout = (args["timeout"] as? Double) ?? 120
            let start = FileLogSink.monotonicMs()
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let llm = pipeline.llmManager.local
                if pipeline.isReady && !PersonaStore.shared.applyPending && !llm.parkedForBackground && !llm.reloadInFlight {
                    return ["ready": true, "waitedMs": FileLogSink.monotonicMs() - start,
                            "blockedAttempts": OfflineGuard.shared.blockedAttempts]
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw HarnessError("timeout waiting for pipeline ready; status=\(pipeline.loadingStatus ?? "-") error=\(pipeline.currentError ?? "-")")
        }
        h.register("lock_status") { _ in
            let app = UIApplication.shared
            let scenes = app.connectedScenes.map { scene -> String in
                switch scene.activationState {
                case .foregroundActive: return "foregroundActive"
                case .foregroundInactive: return "foregroundInactive"
                case .background: return "background"
                case .unattached: return "unattached"
                @unknown default: return "unknown"
                }
            }
            let appState: String
            switch app.applicationState {
            case .active: appState = "active"
            case .inactive: appState = "inactive"
            case .background: appState = "background"
            @unknown default: appState = "unknown"
            }
            return ["applicationState": appState, "scenePhases": scenes,
                    "protectedDataAvailable": app.isProtectedDataAvailable,
                    "isIdleTimerDisabled": app.isIdleTimerDisabled,
                    "awakeHolders": SceneTracker.shared.awakeHolders.map(\.rawValue).sorted()]
        }

        // Whether the phone has a passcode at all (LocalAuthentication reports passcodeNotSet otherwise).
        h.register("passcode_status") { _ in
            let ctx = LAContext()
            var err: NSError?
            let can = ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err)
            return ["passcodeSet": can, "errorCode": err?.code ?? 0,
                    "error": err?.localizedDescription ?? "",
                    "protectedDataAvailable": UIApplication.shared.isProtectedDataAvailable]
        }

        // MARK: Disk
        h.register("disk_free") { _ in try diskFree() }

        // MARK: Recorders
        h.register("record_state") { args in
            let seconds = (args["seconds"] as? Double) ?? 3
            let intervalMs = max((args["intervalMs"] as? Double) ?? 100, 1)
            let keys = (args["keys"] as? [String]) ?? ["pipeline.state"]
            return try await recordState(seconds: seconds, intervalMs: intervalMs, keys: keys)
        }
        h.register("audio_levels") { args in
            let sampleMs = (args["sampleMs"] as? Double) ?? 3000
            let intervalMs = max((args["intervalMs"] as? Double) ?? 100, 1)
            var r = try await recordAudioLevels(pipeline: pipeline, sampleMs: sampleMs, intervalMs: intervalMs)
            // `idleRMS` = the mean of a dedicated quiet recording (before/after speech): the headline ratio.
            if let idle = args["idleRMS"] as? Double, idle > 0, let peak = r["inputPeak"] as? Float {
                r["dedicatedIdleRMS"] = idle
                r["inputPeakOverDedicatedIdle"] = Double(peak) / idle
            }
            return r
        }
        // AU02: TTS only (no LLM). Returns when playback is done, with the measured duration and tap rate.
        h.register("speak_test") { args in
            guard let text = args["text"] as? String, !text.isEmpty else { throw HarnessError("missing text") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            if let sp = args["speed"] as? Double { pipeline.ttsManager.speed = sp }
            let startedAt = FileLogSink.monotonicMs()
            let st = await pipeline.ttsManager.speak(text)
            return ["startedAtMs": startedAt, "doneAtMs": st.completedAtMs, "spokeMs": st.spokeMs, "audioMs": st.audioMs, "sourceAudibleMs": st.sourceAudibleMs,
                    "speed": st.speed, "chunks": st.chunks, "outputUpdates": st.outputUpdates, "outputHz": st.outputHz,
                    "expectedSpokeMs": st.sourceAudibleMs / max(st.speed, 0.01), "error": pipeline.ttsManager.error ?? ""]
        }
        // AU02/S05: voice name / speed through the real settings + Voice tab path (persisted, applied live). An unknown
        // voice is an error and never downloads; a known voice that is not on disk needs `download: true`.
        h.register("set_voice") { args in
            let voices = VoiceController.shared
            if let v = args["voice"] as? String { try await voices.select(v, download: (args["download"] as? Bool) ?? false) }
            if let sp = args["speed"] { try SettingsStore.shared.set(key: "voice.speed", value: sp) }
            if let v = args["companionEffect"] { try SettingsStore.shared.set(key: "voice.companionEffect", value: v) }
            if let v = args["breathing"] { try SettingsStore.shared.set(key: "voice.breathing", value: v) }
            if let v = args["loudnessBypass"] as? Bool { pipeline.sharedAudio.debugLoudnessBypass = v }
            return ["voice": pipeline.ttsManager.selectedVoice, "speed": pipeline.ttsManager.speed,
                    "playbackRate": pipeline.sharedAudio.playbackRate, "onDisk": VoiceLibrary.onDisk(),
                    "companionEffect": pipeline.sharedAudio.companionEffect, "breathing": pipeline.sharedAudio.breathing]
        }
        // S05: end-of-utterance silence (ms), set through settings and applied to the live recognizer.
        h.register("set_eou") { args in
            guard let ms = (args["ms"] as? NSNumber)?.intValue else { throw HarnessError("missing ms") }
            try SettingsStore.shared.set(key: "voice.eouDebounceMs", value: ms)
            await pipeline.sttManager.setEouDebounce(ms)
            return ["eouDebounceMs": pipeline.sttManager.eouDebounceMs]
        }
        // S05: deletes a voice file (not alba) so download-on-demand and the boot fallback can be proven.
        h.register("delete_voice") { args in
            guard let v = args["voice"] as? String else { throw HarnessError("missing voice") }
            try pipeline.ttsManager.removeVoiceFile(v)
            VoiceController.shared.refresh()
            return ["onDisk": VoiceLibrary.onDisk()]
        }
        h.registerState("voice") {
            let vs = SettingsStore.shared.voice
            return ["persisted": vs.voiceName, "selected": pipeline.ttsManager.selectedVoice, "speed": pipeline.ttsManager.speed,
                    "onDisk": VoiceLibrary.onDisk(), "downloading": Array(VoiceController.shared.downloading),
                    "eouDebounceMs": pipeline.sttManager.eouDebounceMs, "settingsEouDebounceMs": vs.eouDebounceMs,
                    "eouCount": pipeline.sttManager.eouCount,
                    "companionEffect": pipeline.sharedAudio.companionEffect, "breathing": pipeline.sharedAudio.breathing] as [String: Any]
        }
        h.register("inject_burst") { args in
            guard let texts = args["texts"] as? [String], !texts.isEmpty else { throw HarnessError("missing texts") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let gapMs = (args["gapMs"] as? Double) ?? 0
            var stamps: [[String: Any]] = []
            for (i, text) in texts.enumerated() {
                stamps.append(["i": i, "text": text, "atMs": FileLogSink.monotonicMs()])
                pipeline.debugInjectUtterance(text)
                if gapMs > 0, i < texts.count - 1 { try await Task.sleep(for: .milliseconds(gapMs)) }
            }
            return ["injected": stamps]
        }
        // Scheduled in-app action (timing never depends on a Mac round trip).
        h.register("cancel_after") { args in
            guard let ms = args["ms"] as? Double, let cmd = args["cmd"] as? String else { throw HarnessError("missing ms/cmd") }
            let inner = (args["args"] as? [String: Any]) ?? [:]
            let scheduled = FileLogSink.monotonicMs()
            let id = h.startJob(cmd: "__delayed", args: ["ms": ms, "cmd": cmd, "args": inner])
            return ["job": id, "scheduledAtMs": scheduled, "fireAtMs": scheduled + ms]
        }
        h.register("__delayed") { args in
            let ms = (args["ms"] as? Double) ?? 0
            let cmd = (args["cmd"] as? String) ?? ""
            try await Task.sleep(for: .milliseconds(ms))
            let firedAt = FileLogSink.monotonicMs()
            let r = await h.execute(id: "delayed-\(cmd)-\(UUID().uuidString.prefix(6))", cmd: cmd, args: (args["args"] as? [String: Any]) ?? [:])
            if (r["ok"] as? Bool) == false { throw HarnessError("delayed \(cmd) failed: \(r["error"] ?? "?")") }
            return ["firedAtMs": firedAt, "inner": Harness.jsonSafe(r)]
        }

        // MARK: Logging probe: a `.public` field must be readable from OSLogStore AND the file sink
        h.register("log_probe") { _ in
            let token = "probe-\(UUID().uuidString.prefix(8).lowercased())"
            logger.info("[probe] public_field=\(token)")
            FileLogSink.shared.flush()
            let fileText = (try? String(contentsOf: FileLogSink.shared.fileURL, encoding: .utf8)) ?? ""
            let inFile = fileText.contains("public_field=\(token)")
            var osLogLine: String?
            let deadline = Date().addingTimeInterval(5)
            while osLogLine == nil, Date() < deadline {
                let store = try OSLogStore(scope: .currentProcessIdentifier)
                let pos = store.position(date: Date().addingTimeInterval(-30))
                let pred = NSPredicate(format: "subsystem == %@ AND category == %@", VLog.subsystem, "harness")
                for case let e as OSLogEntryLog in try store.getEntries(at: pos, matching: pred) where e.composedMessage.contains(token) {
                    osLogLine = e.composedMessage
                }
                if osLogLine == nil { try await Task.sleep(for: .milliseconds(250)) }
            }
            return ["token": token, "inFileSink": inFile, "inOSLogStore": osLogLine != nil,
                    "osLogLine": osLogLine ?? "", "launchID": FileLogSink.shared.launchID,
                    "file": "harness/logs/\(FileLogSink.shared.fileURL.lastPathComponent)"]
        }
        h.register("log_flush") { _ in FileLogSink.shared.flush(); return FileLogSink.shared.stats }

        // MARK: Network (offline kill probe)
        h.register("net_probe") { args in
            let url = URL(string: (args["url"] as? String) ?? "https://huggingface.co/robots.txt")!
            let before = OfflineGuard.shared.blockedAttempts
            func attempt(_ session: URLSession) async -> String {
                var req = URLRequest(url: url); req.timeoutInterval = 10
                do {
                    let (_, resp) = try await session.data(for: req)
                    return "ok status=\((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                } catch { return "error \((error as? URLError)?.code.rawValue ?? 0) \(error.localizedDescription)" }
            }
            let shared = await attempt(.shared)
            let custom = await attempt(URLSession(configuration: .default))
            let ephemeral = await attempt(URLSession(configuration: .ephemeral))
            return ["shared": shared, "defaultConfig": custom, "ephemeralConfig": ephemeral,
                    "blockedDelta": OfflineGuard.shared.blockedAttempts - before,
                    "blockedHosts": OfflineGuard.shared.blockedHosts,
                    "blockedKinds": OfflineGuard.shared.blockedKinds]
        }

        // G1 #3: raw socket, DNS, Network.framework and background-session probes (same process, real app).
        h.register("net_probe_deep") { _ in
            let before = OfflineGuard.shared.blockedAttempts
            let ip = "1.1.1.1"
            // raw socket
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(443).bigEndian
            inet_pton(AF_INET, ip, &a.sin_addr)
            let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            let rawErr = errno; close(fd)
            // DNS
            var res: UnsafeMutablePointer<addrinfo>?
            let gai = getaddrinfo("example.com", "443", nil, &res)
            if res != nil { freeaddrinfo(res) }
            // Network.framework
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: 443, using: .tcp)
            let seen = NSMutableArray()
            let state: String = await withCheckedContinuation { cont in
                let lock = NSLock(); var done = false
                func fin(_ s: String) { lock.lock(); defer { lock.unlock() }; if !done { done = true; cont.resume(returning: s) } }
                conn.stateUpdateHandler = { st in
                    seen.add("\(st)")
                    switch st { case .ready: fin("ready"); case .cancelled: fin("cancelled"); case .failed(let e): fin("failed \(e)"); default: break }
                }
                conn.start(queue: DispatchQueue(label: "probe.nw"))
                DispatchQueue.global().asyncAfter(deadline: .now() + 6) { fin("timeout") }
            }
            conn.cancel()
            // background session
            let session = URLSession(configuration: .background(withIdentifier: "probe.\(UUID().uuidString)"))
            let task = session.downloadTask(with: URL(string: "https://huggingface.co/robots.txt")!)
            task.resume()
            try await Task.sleep(for: .milliseconds(400))
            let bgState = task.state.rawValue
            session.invalidateAndCancel()
            return ["rawConnectRC": Int(rc), "rawConnectErrnoIsENETUNREACH": rawErr == ENETUNREACH,
                    "getaddrinfoRC": Int(gai), "getaddrinfoIsEAI_NONAME": gai == EAI_NONAME,
                    "nwConnectionState": state, "nwStatesSeen": (seen as NSArray) as! [String], "backgroundTaskState(3=completed)": bgState,
                    "blockedDelta": OfflineGuard.shared.blockedAttempts - before,
                    "blockedKinds": OfflineGuard.shared.blockedKinds,
                    "nwStartsDenied": NWStartCounters.shared.denied, "nwStartsPassed": NWStartCounters.shared.passed,
                    "blockedHosts": OfflineGuard.shared.blockedHosts]
        }

        // G1 #3: independent-egress probe. Fires every Network.framework / socket / URLSession path at a Mac-side
        // listener (scripts/egress_listener.py) so the Mac can say whether anything actually arrived.
        h.register("net_egress_probe") { args in
            guard let host = args["host"] as? String, let tag = args["tag"] as? String,
                  let tcpPort = args["tcpPort"] as? Int, let udpPort = args["udpPort"] as? Int else {
                throw HarnessError("need host, tag, tcpPort, udpPort")
            }
            let mdnsName = (args["mdnsHost"] as? String) ?? ""
            let payload = Data("VLEGRESS:\(tag)".utf8)
            let beforeDenied = NWStartCounters.shared.denied, beforePassed = NWStartCounters.shared.passed
            var out: [String: Any] = [:]
            func nw(_ label: String, _ conn: NWConnection) async {
                let seen = NSMutableArray()
                let q = DispatchQueue(label: "egress.\(label)")
                let st: String = await withCheckedContinuation { cont in
                    let lock = NSLock(); var done = false
                    func fin(_ s: String) { lock.lock(); defer { lock.unlock() }; if !done { done = true; cont.resume(returning: s) } }
                    conn.stateUpdateHandler = { s in
                        lock.lock(); seen.add("\(s)"); lock.unlock()
                        switch s {
                        case .ready: conn.send(content: payload, completion: .contentProcessed { _ in fin("ready+sent") })
                        case .cancelled: fin("cancelled")
                        case .failed(let e): fin("failed \(e)")
                        default: break
                        }
                    }
                    conn.start(queue: q)
                    q.asyncAfter(deadline: .now() + 4) { fin("timeout") }
                }
                conn.cancel()
                out[label] = ["final": st, "seen": (seen as NSArray) as! [String]] as [String: Any]
            }
            // raw sockets
            func sa(_ port: Int) -> sockaddr_in {
                var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(port).bigEndian
                inet_pton(AF_INET, host, &a.sin_addr); return a
            }
            var t = sa(tcpPort)
            let tfd = socket(AF_INET, SOCK_STREAM, 0)
            let trc = withUnsafePointer(to: &t) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(tfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            let terr = errno
            if trc == 0 { _ = payload.withUnsafeBytes { send(tfd, $0.baseAddress, payload.count, 0) } }
            close(tfd)
            out["rawTCPConnect"] = ["rc": Int(trc), "errno": Int(terr)]
            var u = sa(udpPort)
            let ufd = socket(AF_INET, SOCK_DGRAM, 0)
            let src = withUnsafePointer(to: &u) { up in payload.withUnsafeBytes { b in
                up.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(ufd, b.baseAddress, payload.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
            let serr = errno
            var pl = payload
            let smrc: Int = pl.withUnsafeMutableBytes { pb in
                withUnsafeMutablePointer(to: &u) { ap in
                    var iov = iovec(iov_base: pb.baseAddress, iov_len: pb.count)
                    return withUnsafeMutablePointer(to: &iov) { ip in
                        var m = msghdr(msg_name: UnsafeMutableRawPointer(ap), msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                       msg_iov: ip, msg_iovlen: 1, msg_control: nil, msg_controllen: 0, msg_flags: 0)
                        return sendmsg(ufd, &m, 0)
                    }
                }
            }
            let smerr = errno
            close(ufd)
            out["rawUDPSendto"] = ["rc": src, "errno": Int(serr)]
            out["rawUDPSendmsg"] = ["rc": smrc, "errno": Int(smerr)]
            await nw("nwTCPIP", NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(tcpPort))!, using: .tcp))
            await nw("nwUDPIP", NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(udpPort))!, using: .udp))
            if !mdnsName.isEmpty {
                await nw("nwTCPHostname", NWConnection(host: NWEndpoint.Host(mdnsName), port: NWEndpoint.Port(rawValue: UInt16(tcpPort))!, using: .tcp))
            }
            // Bonjour browse for a unique service type
            let browser = NWBrowser(for: .bonjour(type: "_vl\(tag)._tcp", domain: nil), using: .tcp)
            let bseen = NSMutableArray()
            browser.stateUpdateHandler = { s in objc_sync_enter(bseen); bseen.add("\(s)"); objc_sync_exit(bseen) }
            browser.start(queue: DispatchQueue(label: "egress.browser"))
            // multicast group to the mDNS address; on ready send the tag
            let desc = try NWMulticastGroup(for: [.hostPort(host: "224.0.0.251", port: 5353)])
            let group = NWConnectionGroup(with: desc, using: .udp)
            let gseen = NSMutableArray()
            group.stateUpdateHandler = { s in
                objc_sync_enter(gseen); gseen.add("\(s)"); objc_sync_exit(gseen)
                if case .ready = s { group.send(content: payload) { _ in } }
            }
            group.start(queue: DispatchQueue(label: "egress.group"))
            // URLSession (http + ws)
            var http = "n/a"
            do {
                var req = URLRequest(url: URL(string: "http://\(host):\(tcpPort)/\(tag)")!); req.timeoutInterval = 4
                let (_, r) = try await URLSession.shared.data(for: req)
                http = "ok \((r as? HTTPURLResponse)?.statusCode ?? -1)"
            } catch { http = "error \((error as? URLError)?.code.rawValue ?? 0)" }
            out["urlSessionHTTP"] = http
            let ws = URLSession.shared.webSocketTask(with: URL(string: "ws://\(host):\(tcpPort)/ws-\(tag)")!)
            ws.resume()
            try await Task.sleep(for: .seconds(3))
            out["urlSessionWS"] = ["state": ws.state.rawValue]
            ws.cancel()
            browser.cancel(); group.cancel()
            out["nwBrowser"] = (bseen as NSArray) as! [String]
            out["nwGroup"] = (gseen as NSArray) as! [String]
            out["nwStartsDenied"] = NWStartCounters.shared.denied - beforeDenied
            out["nwStartsPassed"] = NWStartCounters.shared.passed - beforePassed
            out["offline"] = OfflineGuard.shared.enabled
            out["blockedKinds"] = OfflineGuard.shared.blockedKinds
            return out
        }

        h.register("net_surface_probe") { args in
            guard let host = args["host"] as? String, let tag = args["tag"] as? String,
                  let tcpPort = args["tcpPort"] as? Int, let udpPort = args["udpPort"] as? Int else {
                throw HarnessError("need host, tag, tcpPort, udpPort")
            }
            return await NetSurfaceProbe.run(host: host, tag: tag, tcpPort: tcpPort, udpPort: udpPort,
                                             cListenPort: (args["cListenPort"] as? Int) ?? 0,
                                             swiftListenPort: (args["swiftListenPort"] as? Int) ?? 0,
                                             listenSeconds: (args["listenSeconds"] as? Double) ?? 8,
                                             only: Set((args["only"] as? [String]) ?? []))
        }

        // MARK: Dev model fetch (R3-1)
        h.register("fetch_model") { args in
            guard let urlString = args["url"] as? String, let url = URL(string: urlString) else { throw HarnessError("missing/invalid url") }
            guard let dest = args["dest"] as? String else { throw HarnessError("missing dest") }
            let expected = (args["expectedSize"] as? Int64) ?? (args["expectedSize"] as? Int).map(Int64.init)
            return try await fetcher.fetch(url: url, dest: dest, expectedSize: expected)
        }
        h.register("list_dev_models") { _ in
            let dir = DevModelFetcher.devModelsDir
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.map { ["name": $0.lastPathComponent,
                                "bytes": (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0] as [String: Any] }
        }
        h.register("delete_dev_model") { args in
            guard let dest = args["dest"] as? String else { throw HarnessError("missing dest") }
            let url = try DevModelFetcher.destination(dest)
            try FileManager.default.removeItem(at: url)
            return "deleted"
        }
    }

    // MARK: - Helpers

    static func diskFree() throws -> [String: Any] {
        var st = statfs()
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        guard statfs(path, &st) == 0 else { throw HarnessError("statfs failed errno=\(errno)") }
        let bs = UInt64(st.f_bsize)
        let free = UInt64(st.f_bavail) * bs
        let total = UInt64(st.f_blocks) * bs
        return ["freeBytes": free, "totalBytes": total, "freeMB": free / 1_048_576, "freeGB": Double(free) / 1_073_741_824]
    }

    static func recordState(seconds: Double, intervalMs: Double, keys: [String]) async throws -> [String: Any] {
        let h = Harness.shared
        let start = FileLogSink.monotonicMs()
        let end = start + seconds * 1000
        var samples: [[String: Any]] = []
        var i = 0
        while samples.count < 20_000 {
            let target = start + Double(i) * intervalMs
            if target > end { break }
            let wait = target - FileLogSink.monotonicMs()
            if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
            let t = FileLogSink.monotonicMs()
            var values: [String: Any] = [:]
            for k in keys { values[k] = h.stateValue(forKey: k) }
            samples.append(["tMs": t - start, "monoMs": t, "values": Harness.jsonSafe(values)])
            i += 1
        }
        return seriesSummary(samples: samples, requestedIntervalMs: intervalMs, start: start, extra: ["keys": keys])
    }

    static func recordAudioLevels(pipeline: VoicePipeline, sampleMs: Double, intervalMs: Double) async throws -> [String: Any] {
        let bridge = pipeline.sharedAudio.bridge
        let levels = bridge.levels
        let start = FileLogSink.monotonicMs()
        var samples: [[String: Any]] = []
        var i = 0
        let startTaps = bridge.inputTapCount
        let startUpdates = levels.snapshot.inputUpdates
        let startOutUpdates = levels.snapshot.outputUpdates
        let drops0 = bridge.drops, streamDrops0 = bridge.streamDrops, rebuilds0 = bridge.poolRebuilds
        var rawIn: [Float] = []
        var inDuringSpeechPeak: Float = 0, speechSamples = 0, speechIn: [Float] = []
        var peakOut: Float = 0, sumOut: Float = 0, sumNorm: Float = 0, peakNorm: Float = 0
        while samples.count < 20_000 {
            let target = start + Double(i) * intervalMs
            if target > start + sampleMs { break }
            let wait = target - FileLogSink.monotonicMs()
            if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
            let t = FileLogSink.monotonicMs()
            let snap = levels.snapshot
            // Output RMS comes from the playback-synchronous tap (AU02), not from the last scheduled buffer.
            let outRMS = snap.outputRMS
            rawIn.append(snap.inputRMS)
            peakNorm = max(peakNorm, snap.input); sumNorm += snap.input
            peakOut = max(peakOut, outRMS); sumOut += outRMS
            if snap.output > 0.05 { inDuringSpeechPeak = max(inDuringSpeechPeak, snap.input); speechSamples += 1; speechIn.append(snap.input) }
            samples.append(["tMs": t - start, "monoMs": t, "inRMS": snap.inputRMS, "inLevel": snap.input, "outRMS": outRMS,
                            "outLevel": snap.output, "speaking": bridge.isSpeaking, "tapCount": bridge.inputTapCount])
            i += 1
        }
        let n = Float(max(samples.count, 1))
        let elapsedS = max((FileLogSink.monotonicMs() - start) / 1000, 0.001)
        // Idle = the quiet floor of this recording (20th percentile, floored away from 0); peak = max.
        let sorted = rawIn.sorted()
        let idle = sorted.isEmpty ? 0 : sorted[min(Int(Double(sorted.count - 1) * 0.2), sorted.count - 1)]
        let peak = sorted.last ?? 0
        let stats = levels.callbackIntervals
        let spacing = levels.levelSpacingMs
        let io = AVAudioSession.sharedInstance()
        var extra: [String: Any] = [
            "inputPeak": peak, "inputIdle": idle, "lockMisses": bridge.lockMisses,
            "inputPeakOverIdle": idle > 0 ? peak / idle : NSNull(),
            "inputPeakLevel": peakNorm, "inputMeanLevel": sumNorm / n,
            "peakIn": peak, "peakOut": peakOut, "meanOut": sumOut / n,
            "tapsPerSecond": Double(bridge.inputTapCount - startTaps) / elapsedS,
            "levelUpdatesPerSecond": Double(levels.snapshot.inputUpdates - startUpdates) / elapsedS,
            "inputUpdateIntervalMs": stats.p95Ms,
            "callbackIntervalMs": ["count": stats.count, "mean": stats.meanMs, "p95": stats.p95Ms, "max": stats.maxMs],
            "levelStepMs": ["mean": spacing.mean, "max": spacing.max],
            "ioBufferMs": io.ioBufferDuration * 1000,
            "preferredIOBufferMs": io.preferredIOBufferDuration * 1000,
            "sessionSampleRate": io.sampleRate,
            "tapKind": "AVAudioSinkNode", "sttChunkMs": bridge.sttChunkSeconds * 1000,
            "poolFormat": bridge.poolFormat, "poolFree": bridge.poolFreeCount,
            "drops": bridge.drops - drops0, "streamDrops": bridge.streamDrops - streamDrops0,
            "dropsTotal": bridge.drops, "streamDropsTotal": bridge.streamDrops,
            "poolRebuilds": bridge.poolRebuilds, "poolRebuildsDuring": bridge.poolRebuilds - rebuilds0,
            "unsupportedBuffers": bridge.unsupportedBuffers,
            "missedWrites": levels.snapshot.missedWrites,
            "outputBuffersScheduled": bridge.outputBuffersScheduled,
            // Mean/p95 of the input level while the speaker is playing (the echo-leak measure); the single-sample peak
            // is reported too (the VP canceller can leak one 10 ms sample at speech onset).
            "inputDuringSpeech": speechIn.isEmpty ? 0 : speechIn.reduce(0, +) / Float(speechIn.count),
            "inputDuringSpeechP95": speechIn.isEmpty ? 0 : speechIn.sorted()[min(Int(Double(speechIn.count - 1) * 0.95), speechIn.count - 1)],
            "inputDuringSpeechPeak": inDuringSpeechPeak, "speechSamples": speechSamples,
            "outputUpdatesPerSecond": Double(levels.snapshot.outputUpdates - startOutUpdates) / elapsedS,
            "outputTapInstalled": pipeline.sharedAudio.isOutputTapInstalled,
            "playbackRate": pipeline.sharedAudio.playbackRate,
        ]
        if let tap = pipeline.sharedAudio.debugTapFormat { extra["tapFormat"] = tap }
        return seriesSummary(samples: samples, requestedIntervalMs: intervalMs, start: start, extra: extra)
    }

    private static func seriesSummary(samples: [[String: Any]], requestedIntervalMs: Double, start: Double,
                                      extra: [String: Any]) -> [String: Any] {
        let ts = samples.compactMap { $0["monoMs"] as? Double }
        var deltas: [Double] = []
        for (a, b) in zip(ts, ts.dropFirst()) { deltas.append(b - a) }
        var out: [String: Any] = extra
        out["count"] = samples.count
        out["startMs"] = start
        out["requestedIntervalMs"] = requestedIntervalMs
        out["meanIntervalMs"] = deltas.isEmpty ? 0 : deltas.reduce(0, +) / Double(deltas.count)
        out["maxIntervalMs"] = deltas.max() ?? 0
        out["monotonic"] = zip(ts, ts.dropFirst()).allSatisfy { $0 < $1 }
        out["samples"] = samples
        return out
    }
}

/// Chunked `URLSessionDataDelegate` download to `Documents/models/dev/<dest>` with streaming
/// SHA-256 (CryptoKit). Resumes from `<dest>.part` with a Range request when present.
final class DevModelFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static var devModelsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("models/dev", isDirectory: true)
    }

    static func destination(_ dest: String) throws -> URL {
        guard !dest.isEmpty, !dest.contains(".."), !dest.hasPrefix("/") else { throw HarnessError("invalid dest '\(dest)'") }
        return devModelsDir.appendingPathComponent(dest)
    }

    private struct Active {
        var dest: String
        var expected: Int64?
        var handle: FileHandle
        var hasher: SHA256
        var bytes: Int64 = 0
        var resumedFrom: Int64 = 0
        var total: Int64 = 0
        var startMs: Double
        var failure: Error?
        var statusOK = true
        var statusCode = 0
        var continuation: CheckedContinuation<Void, Error>?
        var partURL: URL
    }

    private let lock = NSLock()
    private var active: [Int: Active] = [:]       // by task identifier
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 3600 * 3
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1
        return URLSession(configuration: c, delegate: self, delegateQueue: q)
    }()

    func snapshot() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["active": active.values.map { ["dest": $0.dest, "bytes": $0.bytes + $0.resumedFrom, "total": $0.total] as [String: Any] }]
    }

    private var inFlight = Set<String>()

    /// Streams the existing partial through SHA-256 off the main actor.
    private static func hashPartial(_ part: URL) throws -> (SHA256, Int64) {
        var hasher = SHA256(); var n: Int64 = 0
        let r = try FileHandle(forReadingFrom: part)
        defer { try? r.close() }
        while let d = try r.read(upToCount: 1 << 20), !d.isEmpty { hasher.update(data: d); n += Int64(d.count) }
        return (hasher, n)
    }

    func fetch(url: URL, dest: String, expectedSize: Int64?) async throws -> [String: Any] {
        let final = try Self.destination(dest)
        lock.lock()
        let inserted = inFlight.insert(dest).inserted
        lock.unlock()
        guard inserted else { throw HarnessError("fetch already in flight for '\(dest)'") }
        defer { lock.lock(); inFlight.remove(dest); lock.unlock() }
        let part = final.appendingPathExtension("part")
        try FileManager.default.createDirectory(at: final.deletingLastPathComponent(), withIntermediateDirectories: true)
        var hasher = SHA256()
        var resumed: Int64 = 0
        if FileManager.default.fileExists(atPath: part.path) {
            // Re-hash the existing partial so the final digest covers the whole file.
            (hasher, resumed) = try await Task.detached { try Self.hashPartial(part) }.value
            if let expected = expectedSize, resumed == expected {
                // Partial is already complete: finalise without a (416-prone) Range request.
                let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
                try FileManager.default.moveItem(at: part, to: final)
                logger.info("[fetch] partial already complete dest=\(dest) bytes=\(resumed) sha256=\(sha)")
                return ["bytes": resumed, "sha256": sha, "mbps": 0.0, "seconds": 0.0, "resumedFrom": resumed,
                        "path": "models/dev/\(dest)", "finishedAtMs": FileLogSink.monotonicMs()]
            }
        } else {
            guard FileManager.default.createFile(atPath: part.path, contents: nil) else { throw HarnessError("cannot create \(part.path)") }
        }
        let handle = try FileHandle(forWritingTo: part)
        try handle.seekToEnd()
        var req = URLRequest(url: url)
        if resumed > 0 { req.setValue("bytes=\(resumed)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: req)
        let startMs = FileLogSink.monotonicMs()
        logger.info("[fetch] start dest=\(dest) resumedFrom=\(resumed) expected=\(expectedSize ?? -1)")
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                active[task.taskIdentifier] = Active(dest: dest, expected: expectedSize, handle: handle, hasher: hasher,
                                                     resumedFrom: resumed, startMs: startMs, continuation: cont, partURL: part)
                lock.unlock()
                task.resume()
            }
        } catch {
            lock.lock(); let st = active.removeValue(forKey: task.taskIdentifier); lock.unlock()
            try? st?.handle.close()
            logger.error("[fetch] failed dest=\(dest) error=\(error.localizedDescription); .part kept")
            throw error
        }
        lock.lock()
        guard let st = active.removeValue(forKey: task.taskIdentifier) else { lock.unlock(); throw HarnessError("fetch state lost") }
        lock.unlock()
        try? st.handle.close()
        let totalBytes = st.bytes + st.resumedFrom
        if let expected = expectedSize, totalBytes != expected {
            throw HarnessError("size mismatch: got \(totalBytes) expected \(expected); .part kept for resume")
        }
        let sha = st.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
        try FileManager.default.moveItem(at: part, to: final)
        let seconds = max((FileLogSink.monotonicMs() - startMs) / 1000, 0.001)
        let mbps = Double(st.bytes) / 1_048_576 / seconds
        logger.info("[fetch] done dest=\(dest) bytes=\(totalBytes) sha256=\(sha) mbps=\(String(format: "%.1f", mbps))")
        return ["bytes": totalBytes, "sha256": sha, "mbps": mbps, "seconds": seconds,
                "resumedFrom": st.resumedFrom, "path": "models/dev/\(dest)", "finishedAtMs": FileLogSink.monotonicMs()]
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if var a = active[dataTask.taskIdentifier] {
            a.statusCode = code
            a.total = response.expectedContentLength > 0 ? response.expectedContentLength + a.resumedFrom : 0
            if code == 200 && a.resumedFrom > 0 {
                // Server ignored Range: restart from zero.
                try? a.handle.truncate(atOffset: 0)
                a.hasher = SHA256(); a.resumedFrom = 0
            }
            a.statusOK = (code == 200 || code == 206)
            active[dataTask.taskIdentifier] = a
            lock.unlock()
            completionHandler(a.statusOK ? .allow : .cancel)
        } else {
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var a = active[dataTask.taskIdentifier] else { lock.unlock(); return }
        do {
            try a.handle.write(contentsOf: data)
            a.hasher.update(data: data)
            a.bytes += Int64(data.count)
        } catch {
            a.failure = error      // ENOSPC etc.: stop the transfer, keep .part
            dataTask.cancel()
        }
        active[dataTask.taskIdentifier] = a
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard var a = active[task.taskIdentifier], let cont = a.continuation else { lock.unlock(); return }
        a.continuation = nil
        let failure: Error? = a.failure ?? (a.statusOK ? error : HarnessError("HTTP status \(a.statusCode)"))
        active[task.taskIdentifier] = a
        lock.unlock()
        if let failure { cont.resume(throwing: failure) } else { cont.resume() }
    }
}
#endif
