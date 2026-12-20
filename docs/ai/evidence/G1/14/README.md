# G1 #14: A07 checkpoint failure paths, 12+ turn history-window run, thermal TTFT

## What was done
- `LlamaContext.swift` (DEBUG only): `PrefixFaults` hooks (`setDataFails`: `llama_state_seq_set_data` reports 0; `seqRmFails`: `llama_memory_seq_rm` refuses, as SWA can), `tamperCheckpointHashes()`. A hash mismatch now logs `[llm.prefix] checkpoint hash mismatch`.
- `LocalProviderTests`: `testTamperedCheckpointHashFallsBackToFull`, `testCheckpointSetDataFailureFallsBackToFull` (qwen35, recurrent, checkpoints) and `testSWASeqRmFailureFallsBackToFull` (gemma3 SWA, seq_rm). Each runs a clean 4-turn temp-0 conversation, then a second one where turn 3 is faulted. Asserts: control turn 2 reuses state (`checkpoint` / `seq_rm`), faulted turn is mode `full` with reused 0, and all four replies equal the undisturbed run (so the fallback is correct and state is not corrupted; turn 4 after clearing the fault works).
- Harness `llm_conversation`: `long:true` (18 prompts), per-turn `thermal`/`thermalLabel`, and `coolSeconds` (wait for thermal < serious before each turn).

## Commands and results (iPhone 13 Pro Max)
- `scripts/device.sh test -only-testing:VolocalTests/LocalProviderTests`: 25 tests, 0 failures, incl. the 3 new ones (`G1-14-unit-LocalProviderTests.log`).
- `scripts/device.sh cmd llm_conversation '{"long":true,"maxTokens":40,"coolSeconds":120}'` (`G1-14-conv-18turns-cool.json`): 18 turns on qwen35, history window cut at turns 7, 10, 13, 16 (historyKept 11 -> 7; rolling checkpoint invalid, system checkpoint 197 tokens reused, mode checkpoint, no full fallback). Thermal nominal/fair throughout. TTFT p50 356 ms, p95 894 ms (turn 1, cold full prefill), cut turns 522-581 ms; gate 1.5 s met with margin.
- Same run without cooling while the phone was hot (`G1-14-conv-18turns.json`): thermal serious then critical from turn 10; TTFT p50 789 ms, p95 5983 ms. This shows the earlier "barely under gate" result is OS thermal throttling, not the checkpoint logic: reuse behaviour was identical (all checkpoint) and the same turns were 340-380 ms when cool. The gate is therefore asserted at thermal <= fair, with the per-turn thermal recorded in both files.
- Screenshot `G1-14-after-run.png`: app idle after the run, 621 MB, thermal Fair.

## Why this closes the row
All three failure paths are unit-tested on the device with proof of fallback and output equality; a 12+ turn (18) run crosses the history-window cut four times with per-turn thermal; the TTFT/thermal relation is measured both cool and hot.
