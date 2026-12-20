# G1 #31: live-mic EOU reliability

iPhone 13 Pro Max, DEBUG build, models on device. Utterances are Mac `say` through the real mic path (no `inject_audio`).

## Diagnosis
`VoicePipeline.startListening()` set the tracker to `.listening` BEFORE `STTManager.startListening()`, which silently returns when the ASR is not loaded yet (or no audio engine). A listen request during the ~60 s model load therefore showed "listening" while `inputCaptureActive=false`: nothing reached the ASR, so no EOU ever came (the "first live-mic utterance produced no EOU" symptom). Reproduced: toggle during load returned `"listening"` with `inputCaptureActive:false` (before; see session log). With the old code and a ready pipeline the EOU path itself worked (`G1-31-before.txt`/`-before-log.log`: 4/4 EOUs).

## Fix
- `STTManager.startListening()` now returns Bool (true only when mic capture feeds the ASR loop).
- `VoicePipeline.startListening()` enters `.listening` only on true, otherwise sets `currentError`; `toggleListening()` ignores listen requests while `!isReady` (logged).
- New `VolocalTests/LiveMicStartTests` (2 tests).

## Proof (on device, fresh launch)
| Check | Result | File |
|---|---|---|
| Premature toggle during load | result `idle`, `inputCaptureActive:false`, state idle (no false "listening") | `G1-31-premature-toggle.txt` |
| After ready, toggle | `listening`, `inputCaptureActive:true` | `G1-31-after.txt` |
| 5 live-mic utterances, first one after fresh launch | 5/5 `[stt] eou`: france, cats joke, feeling today, sky colour, three red fruits; each turn completed `reason=complete` rev 1-5 | `G1-31-after-log.log`, `G1-31-after.txt` |
| Screenshot | all 5 user transcripts + replies, "Listening..." | `G1-31-after.png` |
| Unit tests on device | LiveMicStartTests 2/2, with SentenceQueueTests and AudioLevelsTests: 37 tests, 0 failures | `G1-31-unit-test.txt` |

Commands: `scripts/device.sh deploy`, `cmd toggle_listening` (before ready, then after), `scripts/say-to-phone.sh "<text>"` + `cmd wait_turn` x5, `logs`, `shot`, `test -only-testing:VolocalTests/LiveMicStartTests ...`.
