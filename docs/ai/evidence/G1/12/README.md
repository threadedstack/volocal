# G1 #12: K=q8_0-only KV, FA=enabled cases, live think-budget force-close

## What was done
- Unit tests added to `VolocalTests/SamplingParamsTests.swift`:
  - `testKQ8OnlyContextKeepsQuantizedKAndDoesNotRetry`: K=q8_0 with V=f16 under fa auto/enabled/disabled: no retry, K stays q8_0, context generates.
  - `testKQ8OnlyNormalizedForcesFlashAttentionEnabled`: the normal path forces FA on for K=q8_0.
  - `testFlashAttentionMatrixRetriesExactlyWhenVQuantizedWithoutFA`: all 2x2x3 (K,V,FA) combos on the real Qwen3.5 context: retry to f16/auto happens exactly when V is quantized with FA disabled; FA=enabled never retries and generates.
- On-device matrix with the harness `ctx_probe` (`G1-12-ctx-<arch>-<combo>.json`) on Qwen3.5, Llama-3.2, Gemma-3 and LFM2.5: f16/FA enabled, f16/FA disabled, K=q8 under FA auto/disabled(skipNormalize)/enabled, V=q8/auto. All load and generate without retry. Failing combos (V=q8 or K=V=q8 or q4/q4, FA disabled) retry once and end `f16/f16/auto`, `retriedF16: true` (llama32 and qwen35 files). K=V=q8 FA enabled works unretried. Further FA=enabled probes on Llama-3.2 (n_ctx 1000, n_gpu_layers 0 with q8 K/V, K=q4 V=q8, n_batch=n_ubatch=4) all succeeded. Result: on this build FA=enabled itself has no failing input; the only refusal is quantized V with FA disabled, which the retry handles. (Absurd n_ctx values of 300000 and 2000000 hang the main thread in allocation instead of failing; they are out of the legal range, which `normalized()` clamps to 32768, and were not used as evidence.)
- Live think-budget force-close re-run on the device after all fixes: `set_template {thinking:on}`, `set_sampling {temperature:0, seed:7, thinkBudget:24, maxTokens:40}`, `reset_chat`, `inject_transcript`, `wait_turn`. Log (`G1-12-think-log-excerpt.txt`): `[think] budget exceeded think_tokens=24 budget=24 force_closed=true`, then `[think] stripped chars=81 blocks=1`; reply `[mood:thinking] 17 times 23 is 391. Let me check that math...` (`G1-12-think-budget-turn.json`), screenshot `G1-12-think.png` (viewed, shows the reply).

## Commands and results
`scripts/device.sh test -only-testing:VolocalTests/SamplingParamsTests` on the iPhone 13 Pro Max: 31 tests, 0 failures, TEST SUCCEEDED (`G1-12-unit.log.gz`), including the 3 new tests and `testThinkBudgetForceClosesLiveModel`.

## Why this completes the row
K=q8_0-only is exercised in unit tests and on four architectures; every FA=enabled combination was run and shown to succeed, while the real failure (quantized V without FA) is tested for exact retry behaviour; and the think-budget force-close was re-run live on the device with the current build.
