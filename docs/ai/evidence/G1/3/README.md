# G1 #3: OfflineGuard coverage holes closed

Device: iPhone 13 Pro Max (3D3E58F9-...), Debug build.

## What was missing (H01)
`OfflineGuard` only covered URLSession traffic through sessions built after it was enabled: it missed (1) background URLSessions, (2) sessions created before the guard was configured, (3) Network.framework and raw sockets.

## What was built
- `Volocal/Debug/OfflineGuard.swift`
  - `NSURLSessionTask.resume` is swizzled. A task whose session lacks the blocking protocol (background session, run out of process by nsurlsessiond, or any session built before enabling) is recorded (`background-session` / `foreign-session`) and cancelled before it starts.
  - The `.default`/`.ephemeral` configuration getters only add the blocking protocol while the guard is enabled, so early-built sessions are real "pre-guard" sessions.
  - `blockedKinds` (per mechanism counts) added next to `blockedHosts`; exposed in the `net` state and `net_probe`.
  - Swift callbacks for `NWConnection.start(queue:)` and `NWConnectionGroup.start(queue:)`: the connection is cancelled before start (it only ever reports `cancelled`), host recorded (`nwconnection`, `nwconnectiongroup`); loopback and unix endpoints allowed.
- `Volocal/Debug/NetHook/` (fishhook, BSD, + `VLNetHook.c`): rebinds `connect`, `connectx`, `sendto` (ENETUNREACH), `getaddrinfo` (EAI_NONAME), `nw_connection_start`, and the Swift symbols for `NWConnection.start`/`NWConnectionGroup.start` (swiftcall hooks). Loopback/AF_UNIX/localhost pass. Bridging header + search path in `project.yml`. Finding: the shared-cache Network overlay's internal calls cannot be rebound (an `nw_connection_start` hook alone was never called on device), so the Swift entry symbols, which every app-image/package call goes through, are hooked.
- New harness command `net_probe_deep` (raw socket, DNS, NWConnection, background session in the live app process).

## Re-work after verifier rejection (first-use NWConnection "timeout")
Root cause: the Swift `NWConnection.start(queue:)` hook called `conn.cancel()` BEFORE the real start. A connection that is cancelled before `start` has no queue yet, so Network.framework drops the `cancelled` state callback; the connection then reports nothing (probe saw `nwStatesSeen []`, "timeout"). Later runs only appeared to work because of timing. The earlier "stale build" explanation was wrong and is withdrawn.
Fix: the hook now runs the REAL start first (installs the queue and state handler) and cancels immediately afterwards (`vl_offline_nwconnection_cancel`, same for groups and browsers), so `cancelled` is delivered deterministically; states seen are now `["preparing","cancelled"]`, never `ready`.
Coverage additions: `sendmsg` hook (unconnected UDP), `ws://`/`wss://` URLSession tasks (interceptTask and the blocking URLProtocol now accept ws/wss), and `NWBrowser.start` (Bonjour discovery). `send`/`write` need a connected socket, which `connect`/`connectx` already block. `NWListener` is inbound-only (no egress) and is deliberately not blocked.

## Proof on the phone
- `HarnessTests`: 27 tests, 0 failures (`G1-3-harness-tests.txt`). New: `testNWConnectionCancelledDeterministically` (25 fresh connections, IP and hostname, every one `cancelled`, counter 25) and `testSendmsgWebSocketAndBrowserBlocked` (sendmsg -> -1/ENETUNREACH, ws and wss tasks blocked, NWBrowser counted and never ready). Existing positive-control test shows the same probes reach `ready`/rc 0 with the guard off.
- First-use-after-launch proof on the real app: `terminate` + `launch -VolocalOffline 1` + `wait_ready` + `net_probe_deep` as the FIRST probe, 6 fresh launches (`G1-3-firstuse.txt` launches 1-5, `G1-3-firstuse6.txt` launch 6; launch 6 in the first loop failed only because the app was not running when the command was copied, so it was repeated). All 6: `nwConnectionState "cancelled"`, `nwStatesSeen ["preparing","cancelled"]`, rawConnect -1/ENETUNREACH, getaddrinfo 8, background task completed, blockedDelta 4. `wait_ready` blockedAttempts 0 (`G1-3-offline-ready.json`); `net_probe` shows -1009 for the three URLSession flavors (`G1-3-net-probe.json`); screenshot `G1-3-offline-app.png` (looked at: idle "Tap to start").
- Unit suite `-only-testing:VolocalTests`: 308 tests, 0 failures, TEST SUCCEEDED (`G1-3-unit-suite2.txt`). One earlier run (`G1-3-unit-suite.txt`) had 1 failure in the unrelated `MemoryBudgetTests.testPeakSamplerRealProviderRisesWithAllocation` (memory-sampler timing flake); it passed on rerun. The un-filtered run (`G1-3-full-suite.txt`) has 308 tests, 0 failures, but xcodebuild reports TEST FAILED because the VolocalUITests runner timed out enabling automation mode (device environment, not a test failure).

## Notes
- Tasks of non-protocol sessions are cancelled (NSURLErrorCancelled), not -1009; the guard counter is the authoritative signal.
- Debug only (`#if DEBUG`); the C hooks compile to a no-op otherwise.
