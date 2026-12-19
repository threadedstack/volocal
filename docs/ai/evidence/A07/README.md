# A07 evidence: LLMBackend protocol, LocalLlamaProvider, prefix reuse, hot swap

All runs on the iPhone 13 Pro Max (iPhone14,3), DEBUG build, models already in the app container.

## What was built
- `LLM/LLMBackend.swift`: `LLMEvent` (token, reset, routeChanged, reasoning), `ResetReason`, `LLMBackend` protocol, `HistoryWindow` (6 turns / 600 tokens, 2-turn hysteresis).
- `LLM/LocalLlamaProvider.swift`: the former LLMManager body, now an `LLMBackend` (`streamResponse` -> `AsyncThrowingStream<LLMEvent,Error>`, `cancel`), strict-order hot swap (free, 100 ms settle, load, last request wins), `[llm.local] load ms= footprint=` and `[llm.prefix] mode= reused= ttft_ms=` logs.
- `LLM/LLMManager.swift`: thin coordinator (`local`, `backend`, `backendOverride`, `swapModel`).
- `LLM/LlamaContext.swift`: prefix reuse. `seq_rm` on non-recurrent models; `llama_state_seq_*` system + rolling checkpoints on recurrent/hybrid models (hash-keyed by token prefix); dirty-on-abort; live-context counter.
- `Pipeline/VoicePipeline.swift`: consumes only `LLMBackend` events; `.reasoning` signal only, restart/continue reset semantics, route log, stream failure surfaced.
- `Debug/HarnessCommandsLLM.swift`: `llm_conversation`, `llm_parity`, `llm_swap`, `llm_history_window`, `llm_prefix_reuse`, `llm_backend_probe`; `state.llm.backend/prefix/...`.

## Results vs acceptance
| Criterion | Result | Evidence |
|---|---|---|
| Unit tests on device | `LocalProviderTests` 19/19; full `VolocalTests` 227/227, 0 failures | `unit-tests-LocalProviderTests.txt`, `A07-full-suite.log` |
| Mock `.reasoning` reaches pipeline, never spoken/parsed/in history | pass (`testReasoningEvent...`, `A07-backend-probe.json`: reasoningSignals=1, not in spoken/history) | |
| Restart / continue semantics | pass (unit test + probe: history `Fresh start. All done.`) | `A07-backend-probe.json` |
| Swap ordering, never two contexts, last wins | pass (`liveContextsAtLastCreate == base+1`, racing loads: second wins) | `testSwapNeverHoldsTwoContexts...`; `state.llm.peakLiveContexts` |
| Reuse > 0 and lower TTFT on turn 2+ for non-recurrent model | gemma3 and llama3.2: `seq_rm` reused 98/118, 146/165, 184/204 tokens; TTFT ~100 ms vs 184-451 ms full prefill | `A07-parity-gemma.json`, `A07-parity-llama32.json` |
| qwen35 result recorded; temp-0 output with reuse == without | checkpoint mode on turns 2+ (reused 60, 93, 138 tokens); outputs identical on qwen35, gemma3, llama3.2, lfm2.5 | `A07-parity-*.json` (`equal: true`) |
| R3-7: turn 8-10 TTFT p95 <= 1.5 s, snapshot size | 10-turn real-pipeline run: p50 347 ms, p95 553 ms (max of 10); snapshots ~20-23 MB each (~41 MB for both) on qwen35, 3.4 MB on lfm2.5 | `A07-state-10turn.json`, `A07-10turn.log`, `A07-conv-qwen35-10turns.json` |
| R3-14: abort then normal temp-0 turn equals fresh context | pass (`testAbortThenNormalTurnEqualsFreshContext`) | |
| `state.llm.backend == "local"` | yes | `A07-state-10turn.json` |
| Footprint | `[llm.local] load ms=603 footprint=567 ...`; memory command footprint 648 MB with the window peak 650 MB, ceiling 4096 MB | `A07-memory.json` |
| `inject_transcript` x3 a/b (`reset_chat` between) | reuse run: modes full, checkpoint, checkpoint; reuse-off run: full x3 | `A07-run-a-reuse-turns.txt`, `A07-run-b-full-turns.txt`, `A07-10turn.log` |

Screenshot `A07-app-ready.png`: app booted after the final deploy, idle ("Tap to start"), 588 MB. The device thermal label read "Serious" at that moment (after the long test runs); no run was thermally aborted.

## Commands
`scripts/device.sh test -only-testing:VolocalTests/LocalProviderTests`; `scripts/device.sh test -only-testing:VolocalTests`; `scripts/device.sh deploy`; `cmd llm_conversation`, `cmd llm_parity` (default + `dev/gemma-3-1b-it-Q4_K_M.gguf`, `dev/Llama-3.2-1B-Instruct-Q4_K_M.gguf`, `dev/LFM2.5-1.2B-Instruct-Q4_K_M.gguf`), `cmd llm_backend_probe`, `cmd inject_transcript` / `wait_turn` x10, `cmd memory`, `state`, `shot`.

## Deviations
- Rolling checkpoint is taken one turn lagged during the next prefill (no extra post-turn prefill); see plan.md A07 notes.
- `llm_swap` (harness hot swap between models, overlap race) was implemented, and the swap/race behaviour is covered by the unit test; the harness command itself was not run separately. Hot swap was exercised on device by `llm_parity` with `model=` (swap to dev model and back to the default).
- `[llm.prefix] prefill_ms` under-reports in full mode (async Metal); TTFT is the measured metric.
- `scripts/device.sh test` with no filter fails only because `VolocalUITests` cannot enable automation mode on this device; unit suite is run with `-only-testing:VolocalTests`.
- `segmentObserver` records sentences when queued, so the probe's `spoken` includes sentences queued before a restart; the unit test asserts the discarded text never reaches history.

## Review fixes

| Finding | Verdict | Resolution |
|---|---|---|
| Hot swap race (load inside `LlamaContext.create` not superseded) | Real, major | `loadModel` now chains loads (each waits for the previous load's result), re-checks `loadGeneration` before starting and again after `create`; a superseded context is dropped and `CancellationError` thrown, so `unloadModel()` during a load is no longer undone. New test `testLateSwapRaceNeverHoldsTwoContextsAndNewestWins` starts load B while A is mid-create, polls peak live contexts (<= base+1), checks newest wins and unload-during-load sticks. |
| `historyStart` hint stale after reset/trim | Real, major | The hint is content-anchored (role+text of the message at that index) and ignored (0) when the anchor no longer matches; `VoicePipeline.resetChat()` also calls `LocalLlamaProvider.resetConversationState()`. Test `testResetConversationKeepsAllTurnsOfNewChat` (explicit reset and the stale-anchor case). |
| `.reset(.restart)` leaves in-flight TTS segment | Real, minor, cheap | Restart now also stops TTS, cancels `speakingTask` and releases its tracker slot. `pendingMood` does not exist in the pipeline yet; its clearing stays with the M03 `onParserReset` hook (documented). |
| Evidence weaker than claimed (`llm_swap` not run, TTFT) | Real, minor | `llm_swap` run on the iPhone with `overlap:true` (`A07_swap_after_fix.json`): gemma3 then qwen35, peakContexts 1, overlap first=superseded second=loaded. The 10-turn rerun (`A07_conv_after_fix.json`) all `checkpoint` after turn 1, but the phone was thermal "Serious": TTFT p50 821 ms, p95 1498 ms (under the 1.5 s gate only barely); the earlier cool-device run was p50 347 / p95 553 ms. Not extended to 12+ turns: history-cap cuts are covered by `testHistoryWindowBoundsThePromptAndKeepsPrefixStable`. |
| Missing checkpoint failure tests | Partly real, minor | `testInvalidatedCheckpointsFallBackToFullAndMatch`: discarded checkpoints + invalidated KV give mode `full` and temp-0 output equal to a fresh context. Tampered-hash, `seq_set_data` failure, SWA `seq_rm` failure and swap-while-snapshot-held are not separately injectable without test hooks and remain covered implicitly (restore failure resets memory and falls through to full). Checkpoint bytes (~41 MB on qwen35) are not yet counted in MemoryBudget: deferred to D05. |

Validation on the iPhone: `LocalProviderTests` 22/22, full `VolocalTests` 230/230 (log `A07_unit_full.log`; one earlier run showed 1 failure while the harness app was still resident on the device, a rerun was clean).
