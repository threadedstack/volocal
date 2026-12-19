# H01 Harness v2 — evidence

Device: iPhone 13 Pro Max (3D3E58F9-...), Debug build, team 592V279XBW.

## What was built
- `VLog`/`VLogger`: every log field `.public`; DEBUG lines also go to `Documents/harness/logs/<launchID>.log` (`FileLogSink`, per-line `write(2)`, memory ring on ENOSPC). All 7 existing `Logger` users converted; `scripts/lint-logging.sh` forbids `os.Logger` elsewhere.
- `Harness`: one Task per command, monotonic `startMs/endMs` in responses, duplicate-id suppression, job system (`await`, `jobs`), outbox write-failure retry, `launch`/`net`/`ui`/`fetch` state sections, dotted/indexed state key paths.
- `HarnessCommandsCore`: `ui_action`, `ui_set_text`, `ui_tree`, `wait_ready`, `lock_status`, `disk_free`, `record_state`, `audio_levels` (real input/output RMS added to `AudioBridge`), `inject_burst`, `cancel_after`, `log_probe`, `log_flush`, `net_probe`, `fetch_model`, `list_dev_models`, `delete_dev_model`.
- `UIActionRegistry` + `.harnessControl(id:action:)` / `(id:text:)`; applied to all 4 existing buttons; `scripts/lint-controls.sh` enforces completeness (run by `device.sh test`).
- `OfflineGuard` (`-VolocalOffline 1`, `blockedAttempts`, `blockedHosts`) incl. swizzle of `URLSessionConfiguration.default/ephemeral`.
- Test-host guard (`Harness.isTestHost`): hosted tests never load models/start harness.
- `project.yml`: `VolocalUITests` target + scheme entry, `Perf` configuration (`-O`, `DEBUG PERF`).
- `device.sh`: lock preflight (`lockstate`), derived `cmd` timeouts, launch args via `--`, `CONFIG=Perf`, 0-executed-tests failure, `logpull`, copy retry. New: `fetch-dev-models.sh`, `dev-models.json`, `test-device-sh.sh`, fixtures.

## Results vs acceptance
| Check | Evidence | Result |
|---|---|---|
| Unit tests `HarnessTests` on device | H01-unit-tests.txt, H01-full-suite.txt | 14 HarnessTests + 2 smoke = 16 executed, 0 failures |
| Concurrency: 5 s sleep does not delay ping | H01-concurrency.json | ping ran 1.5 s into the sleep, took 0.4 ms, finished 3.5 s before it; PASS |
| Recorder: >= N samples, monotonic | H01-record.json | 31 samples/3 s, mean interval 100.15 ms, monotonic true |
| File sink survives relaunch | prev-launch-logs/ | probe token written in launch `...094533-ada5` read back after terminate+relaunch via `device.sh logpull` |
| `.public` field readable in OSLogStore AND file | H01-log-probe.json | inFileSink true, inOSLogStore true, line text unredacted |
| Lock preflight | H01-device-sh-unit.txt | device unlocked at run time (cannot lock via devicectl); parse unit-asserted against captured locked/unlocked fixtures (`passcodeRequired` true => locked), unknown => retry then abort |
| ui_action / ui_set_text / ui_tree | H01-ui-action.txt, H01-listening.png | `ui_action pipeline.mic` moved state idle -> listening (screenshot shows "Listening..."), second call back to idle; unknown id returns the list of registered ids |
| Offline kill (R3-26) | H01-offline-ready.json, H01-net-probe.json, H01-offline-state.json | `-VolocalOffline 1` boot: `wait_ready` ok with `blockedAttempts 0`; probes via shared/default/ephemeral sessions all -1009, host recorded |
| audio_levels / cancel_after / jobs / disk_free / lock_status | H01-audio-levels.json etc. | working; cancel_after fired the inner ping after 1.5 s, collected with `await` |
| fetch_model + fetch-dev-models.sh (R3-1) | H01-fetch-*.json | Gemma 3 1B, Llama 3.2 1B, LFM2.5 1.2B downloaded on device, SHA-256 equals HF lfs oid for all three; LFM run resumed from a 342 MB `.part` (`resumedFrom`) |
| XCUITest probe | H01-uiautomation-probe.txt | Runner fails: "Timed out while enabling automation mode" (UI Automation off on device). Recorded as a gap; not a gate per plan |

## Deviations
- LFM2.5 **1.2B** Instruct used instead of 2.6B (plan allows "smallest LFM2 available"; same `lfm2` arch, 731 MB).
- Lock preflight not exercised against a really locked phone (no devicectl lock command): parse is unit-asserted on fixtures.
- Discovered `devicectl copy to` can report failure after delivering the file; `device.sh` retries, so the app now ignores re-delivered command ids (test `testRedeliveredCommandIdRunsOnce`).
- `devicectl process launch` needs `--` before app arguments; fixed in `device.sh`.
- Model downloads were slow (~0.3 MB/s) for the Llama/LFM runs; the Mac-side poll timed out once and the transfer was finished via resume, which doubles as resume evidence.
- Thermal state showed "Serious" in screenshots (heavy builds); not an H01 concern.

## Review fixes

| Finding | Verdict | Resolution |
|---|---|---|
| audio_levels never saw live mic/TTS | real (evidence) | Re-recorded with mic listening (ui_action pipeline.mic) plus cancel_after inject_burst TTS: tapCount 72->192 (~10 taps/s), outputBuffersScheduled=55, peakOut=0.21 (H01-audio-levels.json). outRMS remains the RMS of the last scheduled buffer (approximate, not time-aligned with playback); documented here. |
| SHA re-hash on MainActor; 416; concurrent fetch | real | fetch is no longer MainActor; partial hashed in Task.detached; a .part already equal to expectedSize is finalised without a Range request; per-dest in-flight guard. |
| VLogger .public in Release | real | .public only under DEBUG, .private in Release; debug() autoclosure not evaluated in Release. |
| OfflineGuard coverage / file URLs | real (partial) | canInit restricted to http/https. Background sessions, pre-configure sessions, Network.framework/sockets remain uncovered (residual gap, blockedAttempts==0 proves URLSession traffic only). |
| ui_action ignores disabled / stale | real | Registry tracks isEnabled (re-registered on change); perform/setText refuse disabled controls. Grep-count lint remains a heuristic. |
| Job/cancel_after errors swallowed, id collisions | real | awaitJob and __delayed throw on inner ok:false; delayed runs use unique ids. seenIDs/jobs pruning and MainActor-blocking handlers not changed (debug-only, bounded by session). |
| Lock preflight / XCUITest / Perf | partial | CONFIG=Perf deploy run on device (H01-perf-deploy-state.json shows config Perf). Lock parse still fixture-verified only (physical lock not possible via devicectl); XCUITest remains best-effort (UI Automation off); -only-testing:VolocalTests is the green gate (16/16 pass after fixes). |
