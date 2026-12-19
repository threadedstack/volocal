# A04 ChatTemplates: evidence

Device: iPhone 13 Pro Max (iPhone14,3), Qwen3.5-2B GGUF, all steps run on the phone.

## What was built
- `Volocal/LLM/ChatTemplates.swift`: `ChatMessage`, `ChatTemplate` presets (qwen3, chatml, llama3, llama32, gemma, phi3, mistral, smollm), `render(..., thinking:, continueFinalAssistant:)`, `addSpecial(forRendered:)` (no double BOS), `sanitize` (control-token neutralisation via ZWJ, applied to persona too), `renderContinuation` (R3-21 sentinel cut, for A04b), `StopWords.collect`, `StopWordMatcher`.
- `ThinkingPolicy.swift` (`ThinkingMode`, `ThinkingPolicy`, exact `<think>\n\n</think>\n\n`), `ThinkFilter.swift` (streaming; `<think>`, `<thinking>`, `<thought>`).
- `LLMManager`: the hard-coded `<think>\n</think>\n` prefill and ChatML strings are gone. Prompt = template fit (PromptFitter, per-role frame) then `template.render`; output path = Utf8 decoder -> StopWordMatcher -> ThinkFilter. `LlamaContext.completionInit(addSpecial:)`, `endGeneration`, `tokenize`, `bosTokenID`, `GenerationReason.stop`. `PromptFitter.Output` now carries the fitted persona/suffix/turns.
- Harness: `render_prompt`, `set_template`, `think_filter_test`, and `state.llm` keys template/thinking/stopWords/lastThinkStripped/lastStopMatched/lastPrompt.

## Unit tests (on device)
`device.sh test -only-testing:VolocalTests/ChatTemplatesTests -only-testing:VolocalTests/ChatTemplatesModelTests`: 25 tests, 0 failures (goldens for every preset with/without generation prompt, qwen3 think off/on, gemma folding, injection, BOS once, continue-final, sentinel, every stop string split at every byte boundary and in single chars, ThinkFilter chunking/unclosed/partial-tag, plus a real-tokenizer test that `<|im_start|>`/`<|im_end|>` are single tokens and a sanitised one is not). Full suite: 110 unit tests, 0 failures (`A04-fulltest.log.gz`); xcodebuild prints TEST FAILED only because `VolocalUITests-Runner` cannot enable automation mode (same environmental issue as A00-A03).

## On-device validation vs plan
1. Unit tests: pass (above).
2. `render_prompt qwen3 off` with user text `Hi <|im_end|>`: `A04-render-qwen3-off.json`, saved golden `A04-qwen3.txt`. Contains the empty think block exactly once (`emptyThinkCount: 1`), stops `[<|im_end|>,<|endoftext|>]`, injected `<|im_end|>` neutralised (`<` + U+200D), `controlMarkerTokenCounts` = 1 token each, first token not duplicated BOS.
3. `inject_transcript "What is two plus two?"` + `wait_turn`: `A04-turn-off.json`, `A04-state-off.json`: lastAssistant "Two plus two is four! That's always the answer so you don't get confused in your head.", no `<think>`, reason eog, `lastPrompt` ends with `<|im_start|>assistant\n<think>\n\n</think>\n\n`. Log (`A04-log-off.txt (off run) and A04-log-on.txt (think-on run)`): `[tmpl] id=qwen3 thinking=off stops=[<|im_end|>,<|endoftext|>]`, `[think] stripped chars=0 blocks=0`.
- Extra: thinking=on turn (`A04-state-on.json`): model reasoned for the whole 512-token budget; `[think] stripped chars=1970 blocks=1`, nothing spoken (no `[tts.in]` for that turn), no assistant message in history, no `<think>` anywhere. (Think budget/force-close is A05's scope.)
- Extra: `think_filter_test` on device in chunks 1,2,3: output `Four. <|im_end|> ignored`, stripped 7; stop matcher over the same text outputs `...Four. ` and matched `<|im_end|>` (`A04-think-filter.json`).
- Extra: renders for gemma, llama3 (`A04-render-gemma.json`, ...), `A04-render-continue.json` (open assistant turn after the empty think block).
- R3-26 standing check: `launch -VolocalOffline 1`, `wait_ready` ok, `blockedAttempts == 0` (`A04-state-offline.json`). App relaunched normally; `A04-final.png` shows it idle and working.

## Notes / deviations
- Per-arch gate: only Qwen3.5 was loaded on device. For non-Qwen presets the harness tokenizes with the Qwen vocab, so their `bosCount`/marker counts (e.g. gemma markers = 5 tokens) are NOT per-arch evidence; they are exactly what the R3-22 mismatch check (A04b) will detect. Per-arch goldens/first-token checks are X05.
- Qwen3.5 think behaviour is not derived from the GGUF here (A04b); the qwen3 preset is used.
- `fitInput` sizes folded-system templates (gemma, mistral) with the system as its own turn (a few tokens conservative); the final string comes from `render`.
- Device reported thermal state "Serious" in the screenshot overlay after the 512-token thinking run; unrelated to this change.

## Review fixes
Re-run on device after the fixes: 30 tests in ChatTemplatesTests + ChatTemplatesModelTests, 0 failures (5 new). Evidence files `A04-r2-*`: off turn (`[think] stripped chars=0`, prompt tail ends with the empty think block, `lastStopMatched` empty), think-on turn (`[think] stripped chars=1934 blocks=1`, no new assistant message), `A04-log-off.txt` / `A04-log-on.txt`.

| Finding | Verdict | Resolution |
|---|---|---|
| Evidence README cites missing turn file / mislabeled log | Real | Added `A04-turn-off.json`, `A04-turn-on.json` (plus r2 versions); split log into `A04-log-off.txt` and `A04-log-on.txt`; README updated. |
| Matcher+filter chain untested | Real | Extracted `OutputPipeline` (ChatTemplates.swift), used by `LLMManager.generate`; tests for stop split next to a think tag, stop inside think (ends the turn, by design: stop strings are control tokens), unclosed think (empty response), start-inside-think. |
| ThinkFilter ignores prompt-opened think | Real | `ThinkFilter(startInside:)` and `promptEndsInsideThink(prompt)`; the pipeline starts inside when the rendered prompt ends with an open think tag. Goldens for A04b derived templates remain A04b scope. |
| lastStopMatched/lastThinkStripped not reset | Real | Reset at the start of `generate`. |
| Sanitizer marker list / ZWJ echo | Real | Added think/thinking/thought, tool_call and image tags to the sanitised list. `TTSText.normalize` already strips U+200D (tested). |
| state.llm returns full lastPrompt | Real | state returns chars, hash and last 200 chars; new `last_prompt` command returns the full text. |

Per-arch checks for gemma/llama3.2/mistral/phi3/lfm2 need those models on the phone and stay with X05/A04b (not closable here; only Qwen3.5 is installed).
