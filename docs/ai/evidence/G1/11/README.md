# G1 #11: `[INST]`-style delimiters in the control-token check; thinking-on prefill captured on device

## What was done
- `GGUFTemplateRenderer.textDelimiters` (`[INST]`, `[/INST]`, `[SYSTEM_PROMPT]`, `[/SYSTEM_PROMPT]`, `[AVAILABLE_TOOLS]`, `[/AVAILABLE_TOOLS]`, `[TOOL_CALLS]`, `[TOOL_RESULTS]`, `[/TOOL_RESULTS]`, `<<SYS>>`, `<</SYS>>`) are now extracted by `markers(in:)` and checked by `verify`.
- Rule (this resolves the A04b review note that unconditional single-token checks would false-fail old Mistral vocabularies): a delimiter must tokenize to exactly 1 token, EXCEPT a multi-token result is accepted when the model's own GGUF chat template contains the same delimiter (`modelTemplate`), recorded in `TemplateVerdict.textDelimiters`. A Gemma/Llama GGUF forced onto the Mistral preset is therefore a mismatch; a Mistral-v1 GGUF using `[INST]` as text still passes. `select` and the harness `gguf_select` pass the model template; `gguf_select`/selection JSON report `textDelimiters`.
- Tests (`VolocalTests/GGUFMetadataTests.swift`): `testMarkerExtractionIncludesPlainTextDelimiters`, `testPlainTextDelimitersRuleDependsOnTheModelsOwnTemplate`, `testForcedMistralPresetIsRejectedOnRealVocabularies` (real Gemma 3 and Llama 3.2 vocabularies), `testQwen35ThinkingOnPrefill` (real Qwen3.5 template).

## Commands and results (iPhone 13 Pro Max)
- `scripts/device.sh test -only-testing:VolocalTests/GGUFTemplateTests -only-testing:VolocalTests/GGUFMetadataModelTests` -> 22 + 10 = 32 tests, 0 failures, TEST SUCCEEDED (`G1-11-unit.log`).
- `scripts/device.sh deploy`, `wait_ready`, then `render_prompt {templateId:gguf, continueFinalAssistant:true, messages:[system,user,assistant "<mood:happy>"]}` on the loaded Qwen3.5 (default model):
  - thinking on (`G1-11-render-thinking-on-prefill.json`): prompt ends `<|im_start|>assistant\n<think>\n<mood:happy>`, emptyThinkCount 0, 22 tokens: the think block stays open, prefill follows, nothing closed.
  - thinking off (`G1-11-render-thinking-off-prefill.json`): ends `<think>\n\n</think>\n\n<mood:happy>`, emptyThinkCount 1, 24 tokens.
- `gguf_select` on device with real vocabularies (`G1-11-select-*.json`):
  - Gemma 3 1B forced `mistral`: ok=false, mismatched `[INST]`,`[/INST]` (3 tokens each); `auto`: ok=true.
  - Llama 3.2 1B forced `mistral`: ok=false, mismatched `<s>`,`</s>`,`[INST]`,`[/INST]`; `auto`: ok=true.
- `G1-11-final.png`: app idle after the runs (viewed).

## Why this completes the row
Plain-text delimiters are now in the check, with a rule that rejects wrong-preset use on real device vocabularies without false-failing models that legitimately use them as text (unit-proven), and the thinking-on prefilled `render_prompt` is captured from the live device for both thinking modes.
