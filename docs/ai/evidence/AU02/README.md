# AU02 evidence (iPhone 13 Pro Max, `validation/au02.sh`, final run, all checks PASS)

Run: one cold launch with the mic live, speak at 1.0x, then 1.3x, then a Mac `say` mic-liveness check.

| check | result |
|---|---|
| output level 0 before speech, rises during speech, 0 within 200 ms after `[tts] done` | pass (peak ~0.95, `levels-*.csv`) |
| output tap rate | 30.7 Hz (1.0x), 29.7 Hz (1.3x) |
| speed applied | 1.0, 1.3 (time-pitch rate, pitch 0) |
| spoken duration vs source audible duration / speed | 1.0x: 2734 ms vs 2800 ms; 1.3x: 1533 ms vs 1564 ms (limit 15%) |
| speedup (spoke/sourceAudible at 1.0x over 1.3x) | 1.29 (limit 1.15..1.45) |
| AEC `inputDuringSpeech` mean / p95 / peak | 0.000 / 0.000 / 0.000 in both runs (limit 0.15) |
| barge-in / self-interrupt / echo reject / gate reject during own voice | all 0 |
| mic liveness (Mac `say`) | pass |

Measurement fix (root cause of the earlier spoke/speedup failures): `spokeMs` used to include the start latency before
audio is audible, and the expected value used the whole synthesized audio including its leading/trailing silence, while the
TTS output length varies per run. `spokeMs` is now the audible span at the mixer tap (`AudioLevels.audibleSpanMs`) and the
expectation is the audible span of the source audio / speed (`AudibleSpanTracker`, `sourceAudibleMs`), same windows and
threshold. Unit test: `OutputLevelTests.testAudibleSpanExcludesLeadingAndTrailingSilence`.

A02b regression fix (loopback echo self-interrupted on the lane): the echo-injection hook tapped the player node, which now
leads the output level (measured after the time-pitch) by the time-stretch latency, so the echo reached the gate before the
output it is compared against. The hook now taps the main mixer, the same point as the output level. On the iPhone with this
change `validation/a02b.sh` passed loopback echo and inject_audio barge (and every other step) in one full run; a later full
run at the final code failed only the first Mac `say` step (no end-of-utterance arrived within 5 s after a barge that fired
between two sentences, selfInterrupts 0); that step is one of those the reviewer saw fail on main. Other runs of a02b at the
final code could not complete because the shared iPhone was taken over by other lanes (`wait_ready` timeouts). No a02b pass
record is committed.
