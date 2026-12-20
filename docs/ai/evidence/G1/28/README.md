# G1 #28: regenerate M01 prompt-log evidence

Row: `M01-prompt-log.txt` was overwritten empty (0 bytes in build/evidence); regenerate it with the current token count.

## What was done
- `scripts/device.sh deploy` (build, install, launch) of the current code on the iPhone 13 Pro Max.
- Waited for the pipeline to be ready (model loaded), then `scripts/device.sh cmd compose_prompt '{"apply":true}'` (`compose.json`): `tokens=141 instructionTokens=95 moodCount=33 endsWithInstruction=true`.
- `scripts/device.sh logs G1-28-logs`, filtered for `[prompt]` into `prompt-log.txt`. It contains `[prompt] composed persona=Default chars=659` and `[llm] [prompt] tokens=141 instr_tokens=95`. The first two compose lines have no tokens line because the model was not loaded yet (the log is real, not edited).
- Replaced `docs/ai/evidence/M01/M01-prompt-log.txt` (stale: `tokens=230 instr_tokens=184`) and `build/evidence/M01-prompt-log.txt` (empty) with this file.
- Screenshot `final.png` (app idle, ready) viewed.
- `scripts/test-changed.sh` on the device: 314 tests, 0 failures, 20 checks passed+recorded (`test-changed.txt`); includes MoodTests with the real tokenizer asserting instruction <= 100 tokens.

## Why this proves the row
The log is non-empty and carries the current on-device token count (instruction 95, matching G1 #27), produced by the live app's own `[prompt]` logging with the loaded model tokenizer.
