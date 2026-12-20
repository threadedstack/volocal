# G1 #7: true no-LLM (STT+TTS) ceiling and CoreML-first boot order (plan 5g)

Device: iPhone 13 Pro Max, entitled Debug build.

## What changed
- `VoicePipeline.configure` now loads STT, then TTS (both CoreML), then samples `noLLMCeilingBytes`, then loads the LLM. Previously the order was STT, LLM, TTS and the "no-LLM ceiling" was sampled with only STT loaded.
- `MemoryBudget` records boot order (`bootOrder`), `coreMLFirst(_:)` check, both exposed in `snapshot()` (`bootOrder`, `coreMLFirst`); `configure` resets deltas at start and logs `[mem] boot_order=... coreml_first=...`.
- New unit test `testBootOrderTrackingAndCoreMLFirst`.

## Commands
`scripts/device.sh deploy`; poll `scripts/device.sh cmd memory '{"peak":true,"seconds":1}'` until boot done (`G1-7-memory-boot.json`); `scripts/device.sh logs` (`G1-7-boot.log`, `G1-7-memlines.txt`); `scripts/device.sh shot G1-7-ready`; `scripts/device.sh test -only-testing:VolocalTests/MemoryBudgetTests` (`G1-7-memtests.txt`).

## Results
- Log: `component=stt` (116.8 MB) -> `component=tts` (323.0) -> `component=llm` (134.5); `boot_order=stt,tts,llm coreml_first=true`.
- `noLLMCeilingMB` = 4096 (measured with STT+TTS loaded, no LLM), boot peak 585.7 MB = 14.3% of ceiling, `boot_peak_gate=PASS` (<= 0.85).
- Ready screen screenshot (`G1-7-ready.png`) shows the app booted to "Tap to start" with the LLM loaded.
- MemoryBudgetTests: 15 tests, 0 failures, TEST SUCCEEDED on device.

## Why this completes the row
The boot order is now CoreML-first with the LLM last, verified by the on-device log and harness state, and the no-LLM ceiling is sampled after both STT and TTS are resident, as plan 5g/R1 define it. The boot-peak gate still passes.
