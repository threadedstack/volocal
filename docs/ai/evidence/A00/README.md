# A00 Memory entitlement + minimal MemoryBudget: evidence

Device: iPhone 13 Pro Max (iPhone14,3), 5640 MB physical. Config Debug.

## What was built
- `Volocal/Models/MemoryBudget.swift`: `footprint()` (phys_footprint), `available()` (os_proc_available_memory), `ceiling = footprint + available` (cold fallback constant 2.6 GB only if available is 0), `PeakSampler` (100 ms), per-component `measure` deltas, `entitled` detection (searches the signed executable's entitlement blob), `snapshot()`.
- `VoicePipeline.configure` starts the boot peak sampler, records stt/llm/tts footprint deltas, logs `[mem] ceiling=<mb> entitled=<bool> boot_peak_mb=...`.
- `SystemMetrics.appMemoryMB` now delegates to MemoryBudget. Harness: `memory{peak,seconds}` command and `memory` state section.
- `project.yml` entitlement `com.apple.developer.kernel.increased-memory-limit: true` (regenerated `Volocal.entitlements`); automatic provisioning accepted it.
- `VolocalTests/MemoryBudgetTests.swift` (9 tests).

## Results
| | no entitlement | entitled |
|---|---|---|
| ceiling (footprint+available) | **3072 MB** | **4096 MB** |
| available at ready | 2455 MB | 3475 MB |
| boot peak (100 ms sampling) | 617 MB (20%) | 599 MB (14.6%) |
| deltas stt / llm / tts | 112.5 / 168.3 / 325.7 MB | 113.8 / 163.3 / 311.2 MB |

- `codesign` dumps: `A00-codesign-noent.txt` lacks the key, `A00-codesign-ent.txt` contains it. Log lines: `[mem] ceiling=3072.0 entitled=false` vs `[mem] ceiling=4096.0 entitled=true`.
- Peak across a full generation turn (`A00-memory-ent-peak-turn.json`, 2B Qwen3.5 reply): window peak 639 MB, ceiling 4096 MB.
- The A05/D05 gate ceiling is therefore the freshly measured value (4096 MB entitled on this phone), not the 2.6 GB constant. The measured un-entitled ceiling was 3072 MB, higher than the plan's 2.6 GB assumption.
- `extended-virtual-addressing`: NOT needed. The 2B model loads and generates under Metal with the entitlement alone.

## Tests
- `scripts/device.sh test -only-testing:VolocalTests/MemoryBudgetTests`: 9/9 pass on device.
- `-only-testing:VolocalTests` (full unit suite): 25/25 pass (`A00-fulltests-unit.txt`).

## Deviations / notes
- The LLM delta (about 165 MB) is small because the GGUF is mmap'd and Metal-wrapped lazily; weights fault in on first inference (footprint during generation peaked 639 MB). D05 must therefore count `llama_model_size` for weights, as plan R2 already says; the A00 deltas alone must not be used for the LLM.
- Boot order is still STT, LLM, TTS (reordering to CoreML first is A07's job); the TTS delta includes first-inference warmup.
- Running `device.sh test` with no filter reports TEST FAILED even though all 25 unit tests pass: the scheme also includes the pre-existing `VolocalUITests` probe target, which is not related to A00 (not touched). The unit suite run with `-only-testing:VolocalTests` is green.
- Device thermal state read "Serious" in the final screenshot (before-existing heat from repeated builds/tests); memory measurements are unaffected.

## Review fixes
| # | Finding | Verdict | Resolution |
|---|---|---|---|
| 1 | Boot sampler never resets; `task` unguarded | REAL (minor) | `PeakSampler.start()` zeroes peak/samples at each start; `task` guarded by its own `OSAllocatedUnfairLock`. Tests `testPeakSamplerRestartResetsPeak`, `testPeakSamplerStartTwiceDoesNotDoubleStart`. |
| 2 | 5(g) gate only logged; no no-LLM ceiling | REAL (minor) | `bootPeakPasses` (peak <= 0.85*ceiling) logged as `[mem] boot_peak_gate=PASS/FAIL`, exposed in `memory` state (`bootPeakPass`); `noLLMCeilingMB` sampled after STT, before the LLM. Boot is still STT, LLM, TTS, so a true STT+TTS no-LLM ceiling and CoreML-first order are deferred to A07/D05 (the A00 value equals the final ceiling 4096 either way). 100 ms sampling can miss sub-100 ms spikes; accepted, the measured peak is 14.6% of ceiling. |
| 3 | Turn evidence did not show a turn | REAL (major) | Re-captured: `A00-memory-ent-peak-turn.json` (40 s window, 380 samples, peak 636.6 MB) taken while `inject_transcript` + `wait_history` ran a full 2B reply (`A00-turn-history.json`, `A00-turn-inject.json`), plus `A00-turn-ent.log` and `A00-memory-ent-after-turn.json`. `llama_model_size` is now captured (`llmModelSizeMB` = 1255.7 MB). Confirmed: mmap'd/Metal-wrapped weights are NOT in `phys_footprint` (peak 637 MB with a 1256 MB model), so the llm delta (~163 MB) and the ceiling understate real headroom; D05 must add `llama_model_size` (already in plan R2). |
| 4 | noent build not reproducible; Perf not measured; UITests failure uninvestigated | REAL (minor) | No-entitlement build = remove the `com.apple.developer.kernel.increased-memory-limit` line from `entitlements.properties` in `project.yml`, `xcodegen generate`, `device.sh deploy` (3072 MB), then restore. Perf build measured: ceiling 4096 MB, entitled=true, deltas stt/llm/tts 111.7/164.9/306.5 MB, boot peak 593.8 MB (`A00-memory-ent-perf.json`, `A00-perf.log`). Unfiltered `device.sh test`: all 30 unit tests pass; the only failure is `VolocalUITests-Runner`: "Timed out while enabling automation mode" (device UI-automation setting, `build/logs/test.log`), unrelated to A00. |
| 5 | Weak/flaky tests | REAL (minor) | Allocation test now uses a raw page-aligned buffer with a non-zero write to every page; added tests for throwing `measure`, boot gate, `entitled` on the signed test host, restart reset; global-provider tests restored in `tearDown` (XCTest runs a class serially). Unit suite: 30/30 (`A00-fulltests-unit.txt`). |
| 6 | Harness `memory{peak}` sampler leak / unbounded seconds | REAL (minor) | `defer { sampler.stop() }`, `seconds` clamped to 0...120. |
