# A02a evidence: races, epochs, interruption/route recovery, TurnTracker

Device: iPhone 13 Pro Max (3D3E58F9...), Debug build, Qwen3.5-2B + Parakeet + PocketTTS.

## Implemented
- `Pipeline/TurnTracker.swift`: pure turn logic (`PipelineState` moved here, new `.interrupted`). Turn completes only when generation ended AND no segment queued/in flight; all calls are revision-stamped (stale ignored). `VoicePipeline` uses it; the 100 ms `speakingTask` polling is gone; `SentenceBuffer.onSentenceReady` is consumed synchronously (`MainActor.assumeIsolated`) with the turn revision.
- `Audio/SharedAudioEngine.swift`: `playbackEpoch` (stale `.dataPlayedBack` completions ignored), `stopPlayback()` never calls `play()` (stop+reset+epoch++), `AudioBridge` guarded by `OSAllocatedUnfairLock`, idempotent taps (`inputTapInstalled`, `removeTap` first), `isReconfiguring` guard + 150 ms debounce + 400 ms post-restart quiet window, single `restartEngine()` (VP, reconnect, tap, start, play only when running), interruption/route/config-change handlers (`setActive(true)` honouring `shouldResume`), `aecActive` published (barge-in by partial text disabled when false), explicit mic permission (`micPermission`), watchdog = queued audio / rate + 1 s re-evaluated per buffer.
- `STT/ASRControl.swift` + `STTManager`: stream `.bufferingNewest(8)`; EOU/reset flags in a lock-protected control object (never in the lossy stream); the processing task resets the ASR itself right after the EOU, before the next buffer (`[stt] reset applied lag_ms`). Barge-in `interrupt()` no longer resets the ASR; `handleUtterance` no longer fires a free-floating reset.
- History: consecutive user messages merge after an interrupted turn.
- Harness: state `audio`, commands `simulate_interruption`, `simulate_route_change`, `audio_robustness`.

## Unit tests (on device)
`scripts/device.sh test -only-testing:VolocalTests/SentenceQueueTests`: 17/17 pass (TurnTracker sequences, sync callback, stale sentence, history merge, ASR overflow with pending reset still yields a second EOU, stopPlayback on a stopped engine, idempotent capture, stale completion, rate watchdog, bridge thread safety). Full suite: 68 tests, 0 failures (`A02a-fulltest.txt`); xcodebuild still prints `TEST FAILED` only because the VolocalUITests runner cannot enable automation mode on the device (environmental, unrelated: "Timed out while enabling automation mode").

## On-device validation vs plan
1. SentenceQueueTests: pass.
2. 10x "Say hi in four words." each followed by `wait_turn`: 10/10 `ok:true` (`A02a-loop.txt`).
3. Long reply, toggle after ~4 s: state `listening`, `[turn] end reason=interrupted` (log excerpt). Barge-in via `inject_audio` ("Stop, wait. Tell me about the sun." spoken by Mac `say`) interrupted the story and the next turn's user text contained the full words (merged with the dangling user message), then completed. Two consecutive `inject_audio` utterances each produced a turn (ASR reset after EOU works).
4. `simulate_interruption` / `simulate_route_change`, run back to back x2 (plus once mid-speech, `stateBefore=speaking`, `stateDuring=interrupted`, `stateAfter=listening`): every run `restarts:1`, `tapRateRecovered:true` (10 taps/s), `aecActive:true`, no crash (`A02a-sim-*.json`). `audio_robustness` (5 begin/end cycles with doubled calls, `stopPlayback()` x2 on a stopped engine, restart) passes with the app alive (`A02a-robustness.json`).
- Evidence: log lines `[audio] interruption began`, `[audio] interruption ended restarted=true`, `[audio] restart count=N reason=...`, `[turn] end reason=complete|interrupted`, `[stt] reset applied lag_ms=...`; state `audio.aecActive=true`, `pipeline.state="listening"`; screenshot `A02a-listening.png` (shows "Listening...").

## Deviations / findings
- First device run showed a self-induced `routeChange reason=8 (routeConfigurationChange)` 15 ms after enabling VP, causing a second restart. Fixed: only `newDeviceAvailable`, `oldDeviceUnavailable`, `override` route changes trigger recovery (re-verified: exactly one restart per event).
- R3-9 says `restartEngine` is the only `play()` caller. A stopped player (after `stopPlayback()`) must be restarted for the next TTS, so a single private `ensurePlayerPlaying()` (refuses unless the engine is running) is the only caller, reached from `restartEngine` and `scheduleTTSBuffer`.
- Real phone-call interruption is not agent-automatable (documented gap in the plan); the simulation stops the engine and posts the real notifications.
- Barge-in gating thresholds, `selfInterrupts`, `[barge]` log are A02b. Device reported thermal "Serious" during the session (shown in screenshot), unrelated to this item.

## Review fixes

| # | Finding | Verdict | Resolution |
|---|---------|---------|------------|
| 1 | Pipeline reports recovered even when restart failed | Real (major) | `onEngineRestarted` and the toggle path call `audioRecovered` only when ok; otherwise the phase stays `.interrupted` and `currentError` is set. Engine retries with bounded backoff (0.5/1/2 s, `scheduleRetry`). Device: `simulate_interruption {failRecoveries:2}` stayed `interrupted`, forced failures on `interruption-ended` and `retry-1`, recovered on `retry-2` (`A02a-rf-failrestart.json`, `A02a-review-log-excerpt.txt`). |
| 2 | shouldResume=false / manual recovery skipped session reactivation | Real (major) | New `recoverEngine()` (setActive(true) then restart) used by interruption-ended, route/config restarts, retries and the manual toggle. Device: `simulate_interruption {shouldResume:false}` stayed `interrupted` (`stateAfterEndNoResume`), then toggle recovered to `listening` with one restart (`A02a-rf-noresume.json`). |
| 3 | Config changes in the quiet window dropped; dead wait loop | Real (minor) | Quiet-window notifications now schedule a deferred check that restarts if the engine is down; dead `while isReconfiguring` loop removed. |
| 4 | playbackRate unwired; watchdog could clear newer buffers | Real (minor) | Watchdog now calls `stopPlayback()` (epoch bump). Duration math extracted to `playbackDuration` with a real rate test (0.5/1/2). Wiring `playbackRate` to the time-pitch node stays in AU02 (no node exists yet). |
| 5 | Stale-completion test did not exercise the race | Real (minor) | Rewritten: new buffer is scheduled right after `stopPlayback`; asserts count stays 1 and `isSpeaking` stays true. Skips without audio hardware. Added `testRecoverEngineRestartsStoppedEngine`. |
| 6 | `requestReset` dead; stop/restart left stale ASR state | Real (minor) | `stopListening` and `onEngineInterrupted` request an ASR reset, applied by the loop before the first buffer; `startListening` no longer discards the pending flag. Device log shows `[stt] reset applied lag_ms` after each interruption. |
| 7 | Thin evidence | Accepted | Refreshed: 10x loop (`A02a-loop2.txt`) with `[turn] end reason=complete rev=3..12` in `A02a-review-log-excerpt.txt`; 3 mid-speech interruptions (`A02a-mid2.txt`: speaking -> interrupted -> listening, 1 restart each); 2x interruption and 2x route change (1 restart, tap 10/s, aec true); `audio_robustness` ok; full suite 69 tests, 0 failures (`A02a-fulltest-review.txt`; the scheme-level TEST FAILED is the UI runner automation timeout). |

Previously unvalidated, now covered: shouldResume=false path and failed-restart path (simulated; a real call still cannot be automated).
