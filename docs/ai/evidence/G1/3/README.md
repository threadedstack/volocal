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

## Proof on the phone
Unit tests (`HarnessTests`, 25 tests, 0 failures; `G1-3-harness-tests.txt`), new ones:
- `testControlProbesReachNetworkWhenGuardOff`: positive control, with the guard off a raw connect to 1.1.1.1:443 returns 0 and an NWConnection reaches `ready` (so the blocked results below are not vacuous).
- `testRawSocketConnectBlocked` (rc -1, ENETUNREACH, kind connect/connectx, host recorded; loopback not blocked), `testDNSLookupBlocked`, `testNetworkFrameworkConnectionBlocked` (state `cancelled`, never `ready`, kind `nwconnection`), `testNWConnectionGroupAndLoopbackHandling` (group blocked, loopback NWConnection not counted), `testBackgroundSessionBlocked` (task completed, kind `background-session`), `testSessionCreatedBeforeGuardEnabledBlocked` (two pre-guard sessions blocked, kind `foreign-session`, and the same session works again with the guard off), plus the existing `testOfflineGuardBlocksAndRecordsHost`.
- Full suite: 306 tests, 0 failures (`G1-3-full-suite.txt`).

Real app launched with `-VolocalOffline 1` (`G1-3-offline-ready.json`): `wait_ready` ok with `blockedAttempts 0`, so the new hooks do not trip on the legitimate local boot; screenshot `G1-3-offline-app.png` shows the app idle/ready ("Tap to start").
`net_probe_deep` in that process (`G1-3-net-probe-deep.json`): raw connect rc -1/ENETUNREACH, getaddrinfo 8 (EAI_NONAME), NWConnection states `["cancelled"]`, background download task completed without network, blockedDelta 4, kinds background-session/connect/getaddrinfo/nwconnection. `net_probe` still shows the three URLSession flavors failing -1009.

## Notes
- Tasks of non-protocol sessions are cancelled (NSURLErrorCancelled), not -1009; the guard counter is the authoritative signal.
- Debug only (`#if DEBUG`); the C hooks compile to a no-op otherwise.
