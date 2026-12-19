# A05 SamplingParams + ContextInitParams: evidence

Device: iPhone 13 Pro Max. Model: Qwen3.5-2B Q4_K_S (default), plus dev models gemma-3-1b, Llama-3.2-1B, LFM2.5-1.2B.

## Implemented
- `LLM/SamplingParams.swift`: `SamplingParams` (plan defaults, `ranges` metadata, `clamped()`, lenient Codable, `seeded(from:)` GGUF recommendation, `chainStages`), `ReplyBudget` (maxTokens counts only post-`</think>` tokens; think budget force-close).
- `LLM/ContextInitParams.swift`: `ContextInitParams` (nCtx, nBatch, nUBatch auto = 128 when vocab > 150k else 256, threads 2/2 when fully offloaded, KV types, flash attn, mmap), hybrid-arch/30 MB KV rule, `ResidentMeasurements` store.
- `LlamaContext`: sampler chain built from params (old fixed presence-penalty-2.0 chain removed), `[sampler] chain=` log, `ContextLoadReport` with `measuredResidentMB` (phys_footprint around `llama_init_from_model`), one f16/auto retry inside `create` (logs `[llm.local] ctx retry f16`, never reaches the sentinel), `injectText` for forced think close.
- `LLMManager`: `sampling`, `contextParams`, GGUF-seeded defaults, answer-only `maxTokens`, think budget, stop strings, hybrid-arch KV skip.
- Harness: `set_sampling` (incl. `{"reset":true}`), `get_sampling`, `set_context_params`, `ctx_probe`, `ubatch_probe`; `state.llm.sampling/context/contextParams/measuredResident`.

## Unit tests (on device)
`A05-samplingparams-tests.log`: 28 tests, 0 failures (clamp, Codable, chain construction for edge values incl. topK 0/temp 0/mirostat 1,2/NaN, real chain names, temp 0 determinism, seed reproducibility, maxTokens, load report, forced KV failure retry, live think-budget force close). Full suite `A05-fulltest.log.gz`: 188 tests, 0 failures.

## On-device validation
- `set_sampling {temperature:0, seed:7}`; `reset_chat`; `inject_transcript` twice: identical `lastAssistant` (`A05-t0-run1/2.json`, empty diff `A05-t0-diff.txt`); log `[sampler] chain=penalties,top_k,top_p,min_p,temp,greedy`.
- `set_sampling {temperature:1.2, seed:-1}`: two runs differ (`A05-t12-run1/2.json`), chain ends in `dist`.
- `state.llm.sampling` JSON: `A05-state-initial.json`, `A05-sampling-reset.json`.
- Offline launch (`-VolocalOffline 1`): `blockedAttempts == 0`, same temp-0 reply again (`A05-offline-*.json`). Screenshot `A05-final.png` shows the reply on the device.
- Think budget: thinking on, thinkBudget 24, maxTokens 40: `[think] budget exceeded think_tokens=24 force_closed=true`, answer followed (`A05-think-budget-*.json`).

## R2 additions
- n_ubatch sweep on Qwen3.5 (`A05-ubatch-qwen35-Perf.json`, Debug copy too): prefill tok/s for a 618-token prompt 64: 371, 128: 418, 256: 362, 512: 251; max chunk ms 190/385/880/2460; TTFT 1.87/1.90/2.21/3.45 s. 128 is kept (best throughput, bounded chunks).
- KV/retry per arch (qwen35, gemma3, llama3.2, lfm2; `A05-ctx-<arch>-{f16,q8,retry}.json`): q8_0 KV with FA enabled works on all four. Measured resident saving at n_ctx 4096: llama3.2 ~62 MB, gemma3 ~33 MB, qwen35 ~22 MB, lfm2 ~23 MB. So the >= 30 MB rule allows q8 only on llama/gemma; qwen35 and lfm2 (hybrid) stay f16. V=q8_0 with FA disabled makes llama.cpp refuse the context on all four; the single retry yields a working f16 context (`retriedF16: true`, `[llm.local] ctx retry f16`), and the sentinel is untouched (`A05-sentinel.json`).

## Deviations / findings
- Measured `phys_footprint` growth from n_ubatch on this Metal build is small (about +30 MB at 512 vs 128, ~5 MB at 256), far below the plan's 254/508 MB logit-reserve estimate; the GPU-side reserve is not visible in the footprint delta at context init. `measuredResidentMB` is also noisy (0 when freed pages are reused), so the unit test only asserts >= 0. n_ubatch 128 is still chosen for prefill speed and chunk latency, not memory. Default KV stays f16.
- llama.cpp bundled here replaced `use_mmap` with `load_mode`; `useMmap` maps to `LLAMA_LOAD_MODE_MMAP`/`NONE`.
- Default reply cap is now 160 (voice default); GGUF-recommended sampling (none present in Qwen3.5) seeds defaults when `general.sampling.*` exists.
- Persistence per model (A06) and the sampling UI (S02) are out of scope; `ContextInitParams`/`SamplingParams` are Codable for them.
- Thermal state showed "Serious" during the session; no effect on correctness.

## Review fixes
Evidence: `review/` (kv-*, thr-*, t0-*, state-*), unit tests 28/28 and full unit suite 188/188 on the iPhone (`scripts/device.sh test`; the separate UI-test runner could not enable automation mode, an environment limitation unrelated to A05).

| Finding | Verdict | Resolution |
|---|---|---|
| q8_0 KV saving evidence contradicted by noise | Real | Re-measured 3 runs per arch/KV type (`review/kv-*.json`, `measuredResidentMB`): llama3.2 f16 128.7/126.8/128.1 vs q8 0*/68.1/66.0; gemma3 f16 106.9/105.0/105.5 vs q8 56.4/8.7*/55.4 (* = the known freed-page-reuse artefact, discarded as outliers; footprintAfterGenMB/genOverBefore are dominated by process noise 150-440 MB and are not usable). Median saving ~61 MB (llama3.2) and ~49 MB (gemma3), matching the analytic KV size (llama3.2: 16 layers x 8 kv heads x 64 x 2 x 4096 x 2 B = 134 MB f16 vs ~71 MB q8). The earlier gemma3 33 MB figure was a single noisy sample. qwen35/lfm2 are hybrid and are never quantized. Nothing quantizes by default: `shouldQuantizeKV` stays a gate for an explicit user/A06 choice, not wired to auto-enable. |
| Trusted-load retry dropped per-load option changes | Real | `loadModel` now builds `base` (hybrid f16 KV skip + seeded sampling) once; both the sentinel-reduced and the first-failure retry use `reducedOptions(base)`. `nUBatch` is set (min 64) by `reducedOptions`. |
| Duplicate sampling state, `maxTokens` setter reverted | Real | The fire-and-forget push to the context is removed (the manager owns sampling and passes it each turn); the `maxTokens` setter marks the sampling user-set so a later load does not reseed it. |
| Think-budget gaps | Real | `injectText` appends injected tokens to `tokensList` and `llama_sampler_accept`s them; decode cap is `maxTokens + (thinking == .on ? thinkBudget : 0)`, matching `fitPrompt`; a refused injection ends with `.ctxFull` instead of `.max`. |
| Weak tests / thread-count evidence | Real | `measuredResidentMB` test now asserts an upper bound and the report JSON nUBatch; `resolvedThreads` treats the simulator as not offloaded; `ctx_probe` now reports decode tok/s. Qwen3.5 2 vs 6 threads, 3 runs each (`review/thr-*.json`): decode 18.4/10.0/16.1 vs 17.3/16.6/15.3 tok/s, prefill 456/317/396 vs 513/335/360, i.e. within thermal noise, so 2 threads costs nothing and avoids CPU contention with Metal. Temp-0 + seed 7 repeat again identical (`review/state-*.json`); that seed matters at temp>0 is covered by the unit tests (`SamplingParamsTests` seeded sampler tests). `shouldQuantizeKV` documented as not auto-wired. |
| ChatML probe only; `skipNormalize` ships in release | Real (partly) | `skipNormalize` is now `#if DEBUG`. Quantized-KV chat quality per arch with each model's own template stays with X05; K=q8_0-only and FA=enabled-failure combinations remain unexercised beyond the V=q8_0/FA-off case. |
