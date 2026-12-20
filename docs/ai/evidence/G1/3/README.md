# G1 #3: OfflineGuard coverage holes closed

Device: iPhone 13 Pro Max (3D3E58F9-...), Debug build.

## What was missing (H01)
`OfflineGuard` only covered URLSession traffic through sessions built after it was enabled: it missed (1) background URLSessions, (2) sessions created before the guard was configured, (3) Network.framework and raw sockets.

## What was built
- `Volocal/Debug/OfflineGuard.swift`
  - `NSURLSessionTask.resume` is swizzled. A task whose session lacks the blocking protocol (background session, run out of process by nsurlsessiond, or any session built before enabling) is recorded (`background-session` / `foreign-session`) and cancelled before it starts.
  - The `.default`/`.ephemeral` configuration getters only add the blocking protocol while the guard is enabled, so early-built sessions are real "pre-guard" sessions.
  - `blockedKinds` (per mechanism counts) added next to `blockedHosts`; exposed in the `net` state and `net_probe`.
  - Swift callbacks for `NWConnection.start(queue:)` and `NWConnectionGroup.start(queue:)`: the connection is cancelled before start (never started; reports `cancelled`), host recorded (`nwconnection`, `nwconnectiongroup`); loopback and unix endpoints allowed.
- `Volocal/Debug/NetHook/` (fishhook, BSD, + `VLNetHook.c`): rebinds `connect`, `connectx`, `sendto` (ENETUNREACH), `getaddrinfo` (EAI_NONAME), `nw_connection_start`, and the Swift symbols for `NWConnection.start`/`NWConnectionGroup.start` (swiftcall hooks). Loopback/AF_UNIX/localhost pass. Bridging header + search path in `project.yml`. Finding: the shared-cache Network overlay's internal calls cannot be rebound (an `nw_connection_start` hook alone was never called on device), so the Swift entry symbols, which every app-image/package call goes through, are hooked.
- New harness command `net_probe_deep` (raw socket, DNS, NWConnection, background session in the live app process).

## Re-work after second verifier rejection (start-then-cancel let Network.framework run)
Problem: the previous hook ran the REAL `NWConnection/NWConnectionGroup/NWBrowser.start` and cancelled afterwards, so path evaluation, DNS or a SYN could leave in the window, and the only evidence was self-reported.
Fix (`VLNetHook.c`, `OfflineGuard.swift`): a blocked `start` is NEVER forwarded. The hook calls `vl_offline_*_deny`, which marks the never-started object cancelled (`cancel()` on an unstarted object does no network work) and delivers `.cancelled` to the caller's state handler (captured before cancel) on the caller's queue. `NWStartCounters` counts `denied` (real start not called) and `passed` (real start called). Probes for the earlier "lost callback" issue are covered: states seen are exactly `["cancelled"]`, deterministically.

## Independent egress proof (not self-reported)
`scripts/egress_listener.py` (copy in this folder) runs on the Mac (no root needed): TCP listener, UDP listener and a 224.0.0.251:5353 mDNS listener, logging anything that arrives. New harness command `net_egress_probe` fires, from the app on the iPhone, to the Mac's tailnet address 100.119.72.125: raw TCP connect, raw UDP sendto, raw UDP sendmsg, NWConnection TCP (IP), NWConnection UDP (IP), NWConnection TCP by hostname (`lances-macbook-pro.local`), NWBrowser for a unique Bonjour type, NWConnectionGroup multicast to 224.0.0.251:5353, URLSession HTTP and ws://. Each sends a payload `VLEGRESS:<tag>` once connected.
- Positive control, guard off (`G1-3-egress-control-mac.log`, `-phone.json`): the Mac logged 2 TCP connects+data, 3 UDP datagrams, HTTP GET and WebSocket upgrade request, all from 100.94.211.17 carrying the tag. So the listener sees this traffic when it exists.
- Guard on, 3 fresh `-VolocalOffline 1` launches, probe as the first action (`G1-3-egress-blocked{1,2,3}-mac.log` / `-phone.json`): the Mac logged ZERO events from the app in all three (only the listener's own READY line). Phone side each time: rawTCP/UDP connect/sendto/sendmsg rc -1 errno 51 (ENETUNREACH on device), nwTCPIP/nwUDPIP/nwTCPHostname/nwBrowser/nwGroup states exactly `["cancelled"]`, URLSession HTTP -1009, ws task blocked, `nwStartsDenied 5`, `nwStartsPassed 0`.
- One mDNS line appears in `blocked2` log: a response about `_remotepairing._tcp` from 192.168.0.10 (the phone's iOS pairing daemon, a system service). It does not contain the probe tag, no query for the probe's unique `_vlblk2._tcp` type appeared, and no TCP/UDP from the app arrived; it is OS background traffic, not app egress. (iOS also denied local-network access to the app's NWBrowser in the control run, `NoAuth`, so the Bonjour/multicast legs cannot show a positive control; for those the proof is that the real `start` is never invoked: `nwStartsPassed 0`, enforced by construction and asserted by tests.)
- DNS by NWConnection hostname is covered by the same construction (the real start, which does name resolution, is never called; `getaddrinfo` is separately hooked).

## Proof on the phone
- `HarnessTests`: 27 tests, 0 failures, TEST SUCCEEDED (`G1-3-harness-tests.txt`). `testNWConnectionCancelledDeterministically` now also asserts denied == 25 and passed == 0; browser/group tests assert `cancelled` reported and passed == 0. The positive-control test shows the same probes reach `ready`/rc 0 with the guard off.
- Real app first-use probe (`G1-3-net-probe-deep.json`): fresh launch with `-VolocalOffline 1`, `net_probe_deep` first: `nwConnectionState "cancelled"`, `nwStatesSeen ["cancelled"]`, rawConnect -1/ENETUNREACH, getaddrinfo EAI_NONAME, background task completed, blockedDelta 4, nwStartsDenied 1, nwStartsPassed 0.
- Screenshot `G1-3-offline-app.png` (looked at: idle Volocal screen, "Tap to start").
- Unit suite `-only-testing:VolocalTests`: 308 tests, 0 failures, TEST SUCCEEDED (`G1-3-unit-suite.txt`).

## Notes
- Tasks of non-protocol sessions are cancelled (NSURLErrorCancelled), not -1009; the guard counter is the authoritative signal.
- Debug only (`#if DEBUG`); the C hooks compile to a no-op otherwise.
