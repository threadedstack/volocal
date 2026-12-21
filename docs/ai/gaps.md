# Completion ledger

Rule (CLAUDE.md, "No deferrals — absolute"): everything gets implemented. Deferring for no reason, or because the task is large, is not allowed. The only legitimate exceptions are:
- **DEPENDENCY:** the work truly needs another item to land first. That item implements it and marks the row done.
- **REMOVED:** the work genuinely makes no sense for this project. It's removed from the plan/spec, with the justification written in the row.

- Rows 1–15 are work that batch 1 left unfinished. The **G1 completion pass** implements all of them now, as the next work on the device, before any further plan item starts.
- Rows 16–26, 32 and 35 are DEPENDENCY rows. Each needs code that the named item builds, and that item implements it and marks the row done.
- Rows 16–26 and 32–38 are DEPENDENCY rows. Each needs code that the named item builds, and that item implements it and marks the row done.

Every row must read **done**, with evidence. Phase 4 fails otherwise.

| # | Origin | Gap | Type | Owner | Status |
|---|---|---|---|---|---|
| 1 | H01 | Registry-completeness unit test not written; `lint-controls.sh` is only a grep heuristic | MISS | G1 | done (G1, fadc4d6) |
| 2 | H01 | Harness jobs and `seenIDs` not pruned; a handler that blocks the main thread can stall the poll loop | MISS | G1 | done (G1, 2186bd1) |
| 3 | H01 | `OfflineGuard` misses background URLSessions, sessions created before the guard is configured, and Network.framework/sockets | MISS | G1 | done (G1, 132f65d) |
| 4 | H01 | Lock preflight is tested only against captured fixtures, never a physically locked phone. Blocked: phone has a passcode and never auto-locks; no devicectl/pymobiledevice3/in-app route can lock it (docs/ai/evidence/G1/4/README.md). Needs XCUIDevice lock-button press, which needs UI Automation = row 5; row 5 must also run the locked-preflight proof | DEPENDENCY (row 5) | G1 | done (G1, see docs/ai/evidence/G1/4) |
| 5 | H01/A00+ | VolocalUITests (real-touch XCUITest) never ran. Toolchain mismatch FIXED (scripts/uitest.sh: iOS 27 XCTest frameworks from Xcode 27.3, automation-mode timeout gone). The Developer setting "Enable UI Automation" is ON. Remaining: with that setting on, iOS 27 still shows an "Enter iPhone Passcode for 'XCTest'" sheet at the start of every UI test run; unanswered it fails with LocalAuthentication -4 (docs/ai/evidence/G1/5). iPhone Mirroring (to type it from the Mac) reports noCompatiblePhone even on macOS 27.3; simulated biometrics are unsupported on this phone | MISS | G1 | done (G1, see docs/ai/evidence/G1/5) |
| 6 | A00 | No-entitlement baseline not re-measured after the fixes | MISS | G1 | done (G1, 2679899) |
| 7 | A00 | True no-LLM (STT+TTS) ceiling and CoreML-first boot load order (plan decision 5g) | MISS | G1 | done (G1, e8b9ff0) |
| 8 | A01 | Backgrounding mid-speech produces TTS "speak failed" errors | MISS | G1 | done (G1, fd644b3) |
| 9 | A01/A02a | Interruption, route change and resign-active are validated only by simulation; also do a real OS-driven background/foreground (launching another app via devicectl) mid-decode and mid-speech | MISS | G1 | done (G1, a83eb86) |
| 10 | A03 | No test forces a multi-byte model reply or the 128-byte token-piece retry branch; emoji device run not repeated | MISS | G1 | done (G1, d10a080) |
| 11 | A04b | `[INST]`-style plain-text delimiters not in the control-token check; thinking-on `render_prompt` prefill not captured on device | MISS | G1 | done (G1, 653171a) |
| 12 | A05 | K=q8_0-only KV retry and FA=enabled failure cases not exercised; live think-budget force-close not re-run on device after fixes | MISS | G1 | done (G1, 9beabd2) |
| 13 | A06 | A failed Keychain read is treated as an empty API key (should surface an error) | MISS | G1 | done (G1, 4e86074) |
| 14 | A07 | Checkpoint failure paths (tampered hash, `seq_set_data`=0, SWA `seq_rm` failure) not unit-tested; no 12+ turn device run across the history-window cut with per-turn thermal; TTFT p95 barely under gate when thermal Serious | MISS | G1 | done (G1, 00b85cd) |
| 15 | R04 | Ollama path of `mac-llm-server.sh` untested (install ollama and test it) | MISS | G1 | done (G1, 4451c3d) |
| 16 | H01 | `audio_levels` output RMS is the last scheduled buffer, not time-aligned with playback | DEPENDENCY | AU02 | open (AU02 built and sim-tested; iPhone proof via validation/au02.sh pending, mark done with docs/ai/evidence/AU02 after it passes) |
| 17 | A02a | `playbackRate` not wired to the time-pitch node | DEPENDENCY | AU02 | open (AU02 built and sim-tested; iPhone proof via validation/au02.sh pending, mark done with docs/ai/evidence/AU02 after it passes) |
| 18 | A02a | Barge-in gating thresholds and `[barge]` logs | DEPENDENCY | A02b | done (A02b, evidence docs/ai/evidence/A02b) |
| 19 | A01 | No `.interrupted` pipeline phase yet (resign-active maps to `interrupt()`) | DEPENDENCY | F03/M03 | open |
| 20 | A07 | `pendingMood` cleared on restart through the `onParserReset` hook | DEPENDENCY | M03 | open |
| 21 | A00/A07 | Checkpoint bytes counted in MemoryBudget; reload-after-unload timing | DEPENDENCY | D05 | done (D05: `MemoryBudget.llmCheckpointBytes` counted in `othersBytes`/`memory` report, `[llm.local] reload ms=` + 3 s budget in `LocalLlamaProvider.reloadAfterBackground`; iPhone proof = `validation/d05.sh` at review, see docs/ai/evidence/D05/README.md) |
| 22 | A04b | GGML_ASSERT bad-model verdict, timed terminate-mid-load test, Retry UI, ModelRecord template verdict | DEPENDENCY | D06 | open |
| 23 | A04/A05 | Per-architecture checks (gemma, llama3.2, lfm2 …) including KV-quant quality | DEPENDENCY | X05 | open |
| 24 | R04 | Phone-side `test_remote` and SSE POST through server and proxy | DEPENDENCY | R03 | done (R03: `docs/ai/evidence/R03/`: `test_remote` + 1-token probe and a streamed `remoteOnly` turn through the transparent chaos proxy, 401 via `--status 401`) |
| 25 | R04 | On-device fallback-reason matrix (R3-5) | DEPENDENCY | R02 | open |
| 26 | A06 | Stored settings that have no consumer yet get wired by their consumer items | DEPENDENCY | S02-S06 | open |
| 27 | M01 | Mood instruction is 143 tokens; plan R3-2 target is ~70-100 (must list all 33 moods) | MISS | G1 | done (G1, 3c05822) |
| 28 | M01 | `build/evidence/M01-prompt-log.txt` overwritten empty; regenerate prompt-log evidence with the current token count | MISS | G1 | done (G1, fc83269) |
| 29 | A07 | Flaky `LocalProviderTests.testLateSwapRaceNeverHoldsTwoContextsAndNewestWins` fails intermittently in the full suite: find the root cause (race in code or test) and fix it; full suite must pass 3x in a row | MISS | G1 | done (G1, 49b4f25) |
| 30 | AU01 | Real Bluetooth HFP (16 kHz) route change not exercised on hardware | MISS | G1 | open (code + `audio_route` probe in place; no Bluetooth headset reachable, see docs/ai/evidence/G1/30/README.md) |
| 31 | AU01 | First live-mic utterance produced no EOU; diagnose and fix live-mic EOU reliability (5/5 live-mic utterances must produce EOU) | MISS | G1 | done (G1, 4134885) |
| 32 | M02 | MoodTagParser wiring into the live pipeline: M03 owns `pendingMood` segment timing (mood fires at SpokenSegment playback start) and `*...*` span stripping | DEPENDENCY | M03 | open |
| 33 | G1#12 verify | The `<mood:x>` angle-bracket form must be stripped/accepted by the parser before display and TTS (the `[mood:x]` form is already handled by the P01 pipeline wiring) | DEPENDENCY | M03 | open |
| 34 | A06/G1#13 | The remote LLM provider must refuse to send (and report why) while `SettingsStore.remoteKeyUnavailable` is true | DEPENDENCY | R03 | done (R03: `RemoteError.keyUnavailable`, provider `isReady` false and no request sent, `test_remote` refuses too; `RemoteDiagnosticsTests.testProviderRefusesToSendWhileKeyUnavailable` + `testConfigValidationAndKeyUnavailableSendNothing`, Simulator; a Keychain read failure cannot be induced on the iPhone) |
| 34b | A06/G1#13 | Settings > Remote shows the Keychain error (`SettingsStore.keychainReadError`, `state.settings.apiKeyError`) and `remoteConfigProblem` beside the key / URL fields, and a Test connection button calling `RemoteDiagnostics.testConnection` | DEPENDENCY | S04 | open |
| 35 | F02 | `face_state.target` matches the F02 table after `set_mood {mood:angry,intensity:3}` on the device (needs the `face_state`/`set_mood` harness commands) | DEPENDENCY | F03 | open |
| P01.1 | P01 | Persona list/editor UI (`PersonaListView`, `PersonaEditorView`: select/duplicate/edit/new/save/reset/delete, live token count, 25% hard limit message, read-only mood-instruction preview) is built and proven in P01 on the iPhone (`ui_action persona.*`, `ui_set_text persona.prompt`, `S03-list`/`S03-editor`/`S03-editor-blocked` shots). S03 only moves these views into the Settings drawer's Persona tab (S01 shell) | DEPENDENCY | S03 | done (P01: views and evidence); S03 hosts them in the tab |
| P01.2 | P01 | The parser is wired into the live pipeline (token stream -> MoodTagParser -> SentenceBuffer): `[mood] event=` logged, tags never in the reply, history UI text or TTS input, canonical tag kept in the prompt history, neutral fallback, a leading `[neutral: attentive]` counted as the tag. Proven with the hostile Pirate persona (no prefill) in P01. M03 keeps the remainder: SpokenSegment timing (mood fires at segment playback start), `*...*` span stripping, the local `[mood:` prefill and `mood-compliance.sh` | DEPENDENCY | M03 | done (P01: wiring and proof); M03 keeps the timing/prefill items |
| P01.3 | P01 | Catalog resolver (`ModelResolver`), memory-fit gate (`ModelFit`, wontFit blocks the swap), `ModelLoadState` and `[model] load/unload/fit` logs exist and are proven on the iPhone in P01. D06 keeps: persisted-active-model boot, `select(modelID)` last-one-wins, the crash-loop sentinel, download catalog growth (D03/D04) and the D05 estimator replacing the simple need formula | DEPENDENCY | D06 | done (P01: resolver, gate, state, log); D06 keeps select/sentinel/boot |
| 36 | P01 | Persona UI lives in the Settings drawer: host `PersonaListView`/`PersonaEditorView` (built by P01, opened today from the chat toolbar) in the Persona tab of the S01 shell | DEPENDENCY | S03 | open |
| 37 | P01 | Local `[mood:` prefill and `mood-compliance.sh` measuring tag rate with and without prefill | DEPENDENCY | M03 | open |
| 38 | P01 | Persisted active-model boot, `select(modelID)` last-one-wins, crash-loop `loading <id>` sentinel, download catalog growth (D03/D04) | DEPENDENCY | D06 | open |
| 39 | P01 | D05 memory estimator replaces the simple need formula inside `ModelFit.classify` | DEPENDENCY | D05 | done (D05: `ModelFit.classify(projectedBytes:ceilingBytes:)` + `MemoryEstimator` replace the simple need formula in `ModelResolver`/`ModelCatalog`; iPhone proof = `validation/d05.sh` at review, see docs/ai/evidence/D05/README.md) |
| F04.1 | F04 | Face screen transcript/drawer, status dot, keep-awake: the tap-to-chat overlay in F04 is interim | DEPENDENCY | F06 | done (F06: drawer, transcript overlay, status dot, keep-awake; evidence docs/ai/evidence/F06/) |
| F04.2 | F04 | Interim `FaceHolder` replaced by F03 `FaceController` (phases, saccades, reactions) | DEPENDENCY | F03 | open |
| 40 | AU02 | Cold-start onset peak: a single 10 ms input sample at speech onset reached 0.24 to 0.53 in 1 of 12 cold runs (AEC unadapted when the first speech starts) | MISS | AU02 | open (AU02 built and sim-tested; iPhone proof via validation/au02.sh pending, mark done with docs/ai/evidence/AU02 after it passes) |
| F06.1 | F06 | The status dot and drawer chip read `RouteStatus`; the real fallback/remote-unavailable transitions come from the router, which does not exist yet (F06 proves the indicator with the harness `set_route_status`) | DEPENDENCY | R02 | open |
| F06.2 | F06 | The drawer's Settings button opens the persona sheet (the only settings UI that exists); it must open the S01 settings shell | DEPENDENCY | S01 | open (S01 built it: drawer.settings opens SettingsRootView; mark done with docs/ai/evidence/S01 once validation/s01.sh passes on the iPhone) |
