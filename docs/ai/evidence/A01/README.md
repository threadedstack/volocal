# A01 LlamaContext correctness: evidence

All runs on the iPhone 13 Pro Max (Qwen3.5-2B Q4_K_S, n_ctx 2048, n_ubatch 128).

## Unit tests (on device)
`scripts/device.sh test -only-testing:VolocalTests` -> 47 tests, 0 failures (`A01-unit-tests.log`, `A01-fulltests-unit.txt`).
New suites: `LlamaContextTests` (12) and `PromptFitterTests` (5).
- 1500-token prompt: chunked prefill (chunks = ceil(tokens/128)), first token returned; 1800-token prompt does not crash; prompt >= n_ctx throws `promptTooLong`.
- `maxTokens=8` stops at exactly 8 (`reason=max`).
- Stale `generationID` yields nothing; overlapping `generate` calls: second stream equals its solo run with the same seed (no tokens from the first).
- Dropped stream terminates the producer (`generationDone`, `isGenerating=false`).
- Cancel during 1500-token prefill: `cancel_ms=9.8 <= 1.5 x max_chunk_ms(361) + 100 = 642` (`A01-cancel-bound.txt`); KV flagged dirty; the next same-seed turn equals a fresh run (R3-14).
- 10k-token persona at n_ctx 1024: persona truncated, mood instruction kept last, prompt fits, first token produced.
- Abort gate refuses decodes after abort and `waitIdle` drains.
Note: a plain `device.sh test` (no filter) reports TEST FAILED only because the VolocalUITests runner cannot enable automation mode on this device (same as A00); all 47 unit tests pass.

## On-device validation
1. Deploy, `wait_ready`.
2. Long prompt via `inject_transcript` + `wait_turn` (`A01-step2-wait_turn.json`, `A01-final-launch.log`): `[llm.prefill] chunks=12 tokens=1423 ...`, `[llm.gen] done id=1 tokens=18 ... reason=eog`. The first run after a fresh install had a 4.3 s slow chunk (GPU warm-up), subsequent chunks are about 370 ms. A 1536+ token prompt is truncated by design (`A01-step2-trunc185.log`: `truncated ... newest_truncated=true`, still completes).
3. Back to back: `inject_burst` with 150 ms gap: turn id=4 `cancel` (tokens=0) then id=5 `eog`; the final answer is for the second prompt. `llm_overlap` (A then B 1200 ms later, no explicit cancel): `[llm.gen] superseded id=2 by id=3`, `cancel_to_return_ms=49.2`, B completes; `A01-step3-llm-overlap.json` shows `bContainsA=false`, `isGenerating=false`.
4. Backgrounding (R2): long reply, Preferences launched via `devicectl`, app relaunched: `[llm.gen] resign_active abort_wait_ms=0.0 idle=true`, `done ... reason=cancel`, `[llm.local] reload ms=0 resident=true`; no `decode_failed`, no fault, no crash in the pulled file log (`A01-final-launch.log`). State afterwards: `llm.isGenerating=false`, pipeline `listening` (`A01-bg-state.json`, `A01-after-bg.png` shows the app live, Listening).
5. End states: `state.llm.isGenerating=false` in `A01-state-after-turn.json` and `A01-step3-state.json`.
6. Log sink check: `[llm.*]` fields are readable (`.public`) in both OSLog (`logs`) and the file sink.

## Deviations
See the "A01 implementation notes" paragraph in plan.md: no `.interrupted` phase yet, no unload until D05 (reload ms=0), 1420-token (not 1500) prompt for the untruncated run because of the 1536-token budget, UI-test runner issue. Observed but out of scope: TTS `speak failed` errors when the app is backgrounded mid-speech (A02a/D05).

## Review fixes
Device runs: `VolocalTests` 51 tests, 0 failures (`A01-review-tests.log`); probes on the iPhone via `llm_resign_probe` (`A01-resign-probe-{0,250,600}.json`, `A01-review-resign.log`).

| # | Finding | Verdict | Resolution |
|---|---|---|---|
| 1 | Resign-active abort erased by `rearm()` before prefill | Real (major) | `LlamaCancelState.suspend()/resume()`: the abort is sticky while inactive and `rearm()` is a no-op, so a queued `completionInit` cannot clear it and its prefill refuses to start. `LLMManager` also has `isInactive` (set on willResignActive, cleared on didBecomeActive), cancels `generationTask`, refuses to start/continue a turn while inactive (re-checked after `fitPrompt`), and the abort now happens even when not yet `isGenerating`. Tests: `testSuspendedAbortSurvivesRearmAndBlocksPrefill`, `testResignBetweenGenerateAndPrefillBlocksTurn`, extended CancelState gate test. Device: probe delayMs=0 -> `aborted_before_prefill`, 0 reply chars, turn started while inactive produced 0 chars. |
| 2 | Backgrounding evidence missed the in-flight wait | Real (major) | `llm_resign_probe` calls the real `willResignActive()` mid-prefill of a ~1350-token prompt: delayMs=250 -> `abort_wait_ms=236.5 idle=true`, delayMs=600 -> `abort_wait_ms=450.1 idle=true`; both `reason=cancel`, no `decode_failed`. This is the blocking wait on an in-flight `llama_decode` (the real OS notification path is the same function; a physical resign mid-decode is still only simulated by calling it directly). |
| 3 | Oversized suffix / tiny budget over budget; no slack; silent empty reply | Real (minor) | `PromptFitter` last resort truncates the protected suffix keeping its end (`suffixTruncated`, logged); fit budget has 8 tokens of slack (BOS/boundary effects); `completionInit` logs `reply_clamped` when the window leaves less room than `maxTokens`. Test: `testSuffixLargerThanBudgetIsTruncatedAndFits`. |
| 4 | Stale completion races with `stopGeneration()` | Real (minor) | `stopGeneration()` bumps `turnSeq` (old run can no longer publish tokens, reason or `isGenerating`), the old task is kept so the next `generate` awaits it, and `Task.isCancelled` is checked right after each `completionLoop` await. Test: `testStopGenerationPublishesNoStaleOutcome`. |
| 5 | Cancel-bound test weak | Real (minor) | Test now cancels at offsets 30/90/200/330/470/700 ms (including right after a chunk starts) and asserts each against `1.5 x max_chunk + 100`; the cold chunk is included, nothing excluded. `A01-cancel-bound.txt`: worst cancel 340.0 ms vs bound 638.2 ms (worst ratio 0.533). |

Closed "unvalidated": decode in flight at resign-active (finding 2). Still not validated: a real phone-call interruption, reload-after-unload timing (D05), `.interrupted` phase.
