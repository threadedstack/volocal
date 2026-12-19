# M01 Mood.swift (vocabulary, aliases, prompt instruction): evidence

## Built
- `Volocal/Face/Mood.swift`: `Mood` (33 cases), non-canonical `aliases` (about 150 words), `resolveExact` (exact/alias only, for M02 bare tags), `resolve` (exact, alias, unique prefix >= 2 chars, Levenshtein <= 2 (<= 1 for words of 3 chars or fewer), ties and unknowns to `.neutral`), `MoodPrompt.instruction()` (all 33 moods in 6 compact groups, 2 few-shot examples).
- `Volocal/Persona/PromptComposer.swift`: default persona (spec text), persona sanitised of `<!--mood-->` markers and `[mood:..]` tags, composer-owned instruction always last, passed to the provider as `protectedSuffix` (never truncated by `PromptFitter`). Logs `[prompt] composed persona=Default chars=<n>`.
- `LLMManager` installs the composed prompt on the local provider at init (`applyPrompt`) and logs `[prompt] tokens= instr_tokens=` after model load (`measurePrompt`).
- Harness `compose_prompt{personaName?,persona?,apply?}` returns prompt, mood list check, token counts.
- `VolocalTests/MoodTests.swift` (13 tests).

## Results
- `scripts/device.sh test -only-testing:VolocalTests/MoodTests`: 13 tests, 0 failures, on the iPhone (includes the token-budget test with the real Qwen3.5 tokenizer).
- Full `-only-testing:VolocalTests`: 243 tests, 0 failures.
- `compose_prompt` (`M01-compose.json`, `A-M01-moods.txt`): `endsWithInstruction=true`, all 33 moods listed (count 33), `instructionTokens=184` (budget 250), total prompt 230 tokens.
- `M01-prompt-log.txt`: `[prompt] composed persona=Default chars=926` and `[prompt] tokens=230 instr_tokens=184`.
- `M01-last-prompt.json`: after `inject_transcript`, the rendered prompt sent to the model has the instruction as the last text of the system block, before the user turn.

## Deviations
- Wiring is through `LLMManager.applyPrompt` + `protectedSuffix` (the existing A01/A07 mechanism) rather than editing a hard-coded string in `VoicePipeline`; the pipeline had no persona string of its own. P01 swaps personas through the same call.
- Default persona text now follows the spec's Default Persona (the previous provider default is replaced at LLMManager init).
- No screenshot: M01 has no UI.

## Review fixes
Re-validated on the iPhone: `-only-testing:VolocalTests` 245 tests, 0 failures (MoodTests 15); `compose_prompt` refreshed (`M01-compose.json`: endsWithInstruction true, 33 moods, instructionTokens=143, prompt tokens=189).

| Finding | Verdict | Resolution |
|---|---|---|
| Instruction 184 tokens vs R3-2 ~70-100 | Real (minor) | Prose trimmed, one example instead of two: 143 tokens. The 33 mood names plus six group labels alone cost about 110 tokens on the Qwen3.5 tokenizer, so 70-100 is not reachable while listing all 33 (R3-2 itself requires all 33). Deviation accepted, within the 250 budget; M03 may tune further. |
| Only local provider gets composed prompt | Real (minor) | Added `LLMManager.systemPrompt` (= `composed.full`); plan notes that remote providers must send it. |
| compose_prompt args differ from plan | Real (minor) | Plan harness table updated; P01 note added to route all persona-setting commands through `applyPrompt`. |
| Thin sanitisation / narrow tests | Real (minor) | `sanitizePersona` now strips dangling `[mood:` fragments; new tests for dangling fragments and for PromptFitter keeping the instruction with a huge persona (budget respected, instruction last). |
