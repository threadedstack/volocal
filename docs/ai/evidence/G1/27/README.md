# G1 #27: mood instruction within the R3-2 token target

Row: M01 instruction was 143 tokens vs the plan R3-2 target of 70-100 (all 33 moods required).

## Change
- `Volocal/Face/Mood.swift` `MoodPrompt.instruction()`: dropped the six group labels, commas and semicolons (each cost tokens); moods are a space-separated list in family order. New text starts "Begin every reply with the literal tag [mood:NAME] (or [mood:NAME:3] for intensity 1-3), NAME one of: ...". Added `MoodPrompt.tokenTarget = 100`.
- `VolocalTests/MoodTests.swift`: token test now asserts `<= tokenTarget` (100) with the real Qwen3.5 tokenizer, plus the new example strings.
- A first, shorter wording (93 tokens, "mood tag like [mood:happy]") was run on the phone and made the model emit invented tags (`[empathy:3]`, `[joy:3]`); it was rejected and replaced by the "literal tag [mood:NAME]" wording, which keeps compliance.

## Results (iPhone 13 Pro Max)
- `compose_prompt` (`compose.json`): `instructionTokens=95` (was 143), `moodCount=33`, `endsWithInstruction=true`.
- `scripts/device.sh test -only-testing:VolocalTests/MoodTests`: 15 tests, 0 failures (`test3.txt`), including the tokenizer test asserting <= 100.
- Full `-only-testing:VolocalTests`: 352 tests, 0 failures (`fulltests.txt`).
- Real generation with the new prompt (`compliance.txt`, via `inject_transcript`): the model emits valid tags `[mood:curious]`, `[mood:sleepy]`, `[mood:angry]`, `[mood:joyful]` for four emotion-eliciting prompts (the first two turns of the run were dropped by timing and are not claimed).

This proves the row: the instruction still lists all 33 moods and is 95 tokens, inside 70-100, measured with the loaded model tokenizer on device, and the model still follows it.
