# G1 #6: no-entitlement baseline re-measured after the fixes

Device: iPhone 13 Pro Max (iPhone14,3), 5640 MB physical, Debug build of current HEAD (all A00..AU01 fixes included).

## Commands
1. Removed `com.apple.developer.kernel.increased-memory-limit` from `project.yml`; `scripts/device.sh deploy` (xcodegen + build + install + launch). `G1-6-codesign-noent.txt`: key absent (grep count 0).
2. Polled `scripts/device.sh cmd memory '{"peak":true,"seconds":1}'` until stt/llm/tts components were all recorded -> `G1-6-memory-noent.json`; boot log lines in `G1-6-noent.log`.
3. Full turn: `cmd memory {peak, seconds:40}` running while `inject_transcript` + `wait_history` ran a real 2B Qwen reply -> `G1-6-memory-noent-peak-turn.json`, `G1-6-turn-inject.json`, `G1-6-turn-history.json`.
4. Restored the entitlement, redeployed, re-measured entitled: `G1-6-codesign-ent.txt` (key present), `G1-6-memory-ent.json`, `G1-6-ent.log`.
5. `scripts/device.sh test -only-testing:VolocalTests/MemoryBudgetTests`: 14 tests, 0 failures, TEST SUCCEEDED (`G1-6-memtests.txt`).

## Results (post-fix)
| | no entitlement | entitled | A00 original no-ent |
|---|---|---|---|
| ceiling (footprint+available) | 3072 MB | 4096 MB | 3072 MB |
| boot peak | 591.8 MB (19.3%) | 580.8 MB (14.2%) | 617 MB |
| deltas stt / llm / tts | 120.4 / 145.0 / 312.4 | 113.7 / 141.2 / 314.8 | 112.5 / 168.3 / 325.7 |
| boot_peak_gate (<=0.85 ceiling) | PASS | PASS | n/a |
| peak across a full generation turn | 647.9 MB (381 samples, 40 s) | | |
| llm_model_mb | 1255.7 | 1255.7 | |

Log: `[mem] ceiling=3072.0 entitled=false boot_peak_mb=591.8`, `boot_peak_gate=PASS`.

## Why this completes the row
The un-entitled baseline was re-measured on the phone with the current code: ceiling is still 3072 MB (unchanged, above the 2.6 GB plan assumption), boot peak and per-component deltas match the original within noise, a full turn peaks at 648 MB (21% of ceiling), and the 0.85 gate passes with no entitlement. The entitled configuration was restored (project.yml and Volocal.entitlements are unchanged in git) and re-verified. Note: boot order is still STT, LLM, TTS; the no-LLM ceiling/CoreML-first order is row 7.
