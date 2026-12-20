# P01 Persona + PersonaStore: evidence

## Built
- `Persona/Persona.swift`: `Persona` (id, name, systemPrompt, defaultModelID, samplingOverrides, isBuiltIn, originalPrompt), `SamplingOverrides` (validated partial sampling keys).
- `Persona/PersonaStore.swift`: create / update / duplicate / delete / select / resetBuiltIn, persisted atomically to `Application Support/personas.json` (corrupt file moved aside, malformed entries dropped, Default re-seeded when missing). Built-in Default carries the exact spec text, can be edited and reset, never deleted. Deleting the active persona falls back to Default. Saves over 25% of n_ctx (measured with the loaded tokenizer) throw `persona.saveBlocked` and write nothing. `applyActive` switches the model first (only when the file is on disk), then installs the composed prompt through `LLMManager.applyPrompt`, then the sampling (persona overrides layered on the model's stored/GGUF sampling; Default reverts both). The model to revert to is persisted (`baseModelID`).
- `Persona/PromptComposer.swift`: `{{key}}` placeholders, pasted copies of the instruction stripped, `composeFitted` truncates the persona (never the instruction) to 25% of n_ctx by bisection on the real tokenizer.
- `VolocalApp` applies the active persona before and after model load. Harness: `persona_crud`, `set_persona`, `state.persona`, `compose_prompt{personaId}` (defaults to the active persona).

## Proof
- Unit: `scripts/test-changed.sh` on the iPhone: 261 tests, 0 failures after rebasing onto main 888899d/be10235 (PersonaTests, 22 tests, included; 18 stale suites re-run and recorded).
- On device: `validation/p01.sh` PASS (`scripts/validate-changed.sh p01`), every assertion printed `ok:` (see the numbered files here):
  - Default reset restores the exact spec text, compared as a string against `docs/ai/initial-spec.md` (03/04); Default cannot be deleted (05).
  - Hostile Pirate ("never use brackets"): rendered prompt = Pirate text, then all 33 moods, instruction last (07, 08, 12 = the prompt actually sent to the model).
  - `state.persona.active=="Pirate"` after a real relaunch (14, 15).
  - Cold persona (`temperature 0.2`, default model gemma-3-1b, fetched and SHA-verified on the phone, 16): select gives temperature 0.2 and the gemma model loaded (`modelSwitch=switched`, 21), remembered base model (22), a turn runs on it (23); select Default reverts temperature and model to the baseline (`reverted`, 24). Duplicate and delete (18, 19).
  - 25% limit: oversized prompt returns `persona.saveBlocked`, persona list unchanged (27, 28).
  - Truncation with the REAL tokenizer (29a): a ~10k-token persona fitted to n_ctx 1024 by `compose_prompt{fitNCtx}` using the loaded model's `tokenCount` is cut to exactly the 256-token limit, instruction intact and last. The unit test's character-count stand-in is no longer the only coverage.
  - Deleting the active persona falls back to Default (30, 31). Phone left on Default with no test personas (34).
- 33-face.png viewed: the chat bubbles show raw `[neutral: attentive]` text because the mood parser is not wired into the pipeline yet (existing ledger rows 32/33, M03).

## Hostile-persona tag rate (reported, per plan)
`11-hostile-tag-rate.json`: 5 turns, no prefill (none exists before M03): 0/5 replies began with a valid `[mood:x]` tag. The model (Qwen3.5-2B) started every reply with a malformed bracket tag (this run: `[neutral attentive thinking]`, `[neutral curious]`); the parser's tolerance and neutral fallback are M03's. This is a measurement, not a pass criterion here (the acceptance is that the instruction is always last, proven above).

## Dependencies (docs/ai/gaps.md rows P01.1-P01.3)
S03 persona UI steps, M03 live mood proof, D06 catalog resolver/memory gate. No row was owned by P01 beforehand.

## Review follow-ups
- Lane rebased onto main (be10235); the G1 rows 30/31 and audio/STT code are untouched, only the 3 P01.x ledger rows were added to docs/ai/gaps.md. Stray `10-turn.tmp` removed (the script deletes it).
- A single `set_persona Default` call immediately after Cold -> gemma once returned no result in an earlier run (not reproducible; two full Cold -> Default cycles, including this run's 21/24, passed). Recorded as a probable transient timeout during the model swap; the harness call uses a 240 s timeout.
