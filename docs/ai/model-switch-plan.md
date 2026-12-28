# Volocal v3 as the default model: spec and plan

Status: reviewed (five adversarial passes, 2026-12-26), awaiting the user's go. Build starts on the user's go.
`docs/ai/initial-spec.md` is updated with these decisions when the work merges.

## 1. Spec

### 1.1 The model
- File `volocal-v3-Q4_K_S.gguf`, 1246308928 bytes, SHA-256 `8d65ae3f42b4759190eeb423302a68cdee8f8fea42e00bad9f7a14e03d161d58`, downloaded from `https://github.com/threadedstack/volocal/releases/download/volocal-v3/volocal-v3-Q4_K_S.gguf`.
- Architecture `qwen35`, quant Q4_K_S, chat template inside the file, thinking off. Tested with llama.cpp b10549.
- Vision projector `mmproj-Qwen_Qwen3.5-2B-f16.gguf` from `bartowski/Qwen_Qwen3.5-2B-GGUF`, 668227136 bytes, SHA-256 `044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36`.
- The GGUF is never committed to git.

### 1.2 Catalog
- `CatalogEntry` gains `var download: URL? = nil`. `downloadURL` returns it when set and the Hugging Face URL otherwise.
- `scripts/build-catalog.py` generates the entry. A SPEC row may carry a download URL. For such a row the script downloads the file once into `~/.cache/volocal-mac/` (the server script's cache), takes the size from disk, hashes it, and reads the geometry from the local file: `geometry()` takes bytes, fed from the local header for this row and from the Hugging Face range request for the others. Size and hash must equal 1.1 or the script exits non-zero. The projector's size and hash come from the `bartowski/Qwen_Qwen3.5-2B-GGUF` tree as for any projector; the script's `MMPROJ` mapping maps a model repo to `(projector repo, filename)`, `threadedstack/volocal` to `(bartowski/Qwen_Qwen3.5-2B-GGUF, mmproj-Qwen_Qwen3.5-2B-f16.gguf)`; the tree is fetched for the projector repo, and a row with a download URL fetches no model-repo tree. The script's `defaultID` is `threadedstack/volocal/volocal-v3-Q4_K_S.gguf`, and `MEASURED_LOAD_MB` is keyed by `volocal-v3-Q4_K_S.gguf`.
- Order of generation: generate the entry, run `est_probe` on the iPhone with the model loaded, put the result in `MEASURED_LOAD_MB`, regenerate.
- Entry: `model` `volocal-v3`, `displayName` `Volocal v3`, `quant` `Q4_K_S`, `hfRepo` `threadedstack/volocal`, `hfFilename` `volocal-v3-Q4_K_S.gguf` (id `threadedstack/volocal/volocal-v3-Q4_K_S.gguf`, local path `hf/threadedstack/volocal/volocal-v3-Q4_K_S.gguf`), `download` the URL in 1.1, `sizeBytes` and `sha256` from 1.1, `params` 1881825088, `minRamGB` 2.4, `thinking` true, `chatTemplateHint` `qwen3`, `recommendedSampling` temperature 0.7 / topK 20 / topP 0.8 / minP 0, tags `["default", "balanced", "thinking"]`, `geometry` from the header, `measuredLoadMB` from `est_probe`, `mmproj` the projector in 1.1.
- `defaultID` is `threadedstack/volocal/volocal-v3-Q4_K_S.gguf`. `ModelCatalog.fallbackEntry` is this entry.
- The catalog lists Volocal v3, Qwen3 1.7B, Gemma 3 1B, Llama 3.2 1B, Llama 3.2 3B and LFM2.5 2.6B.
- `context-calibration.json` is keyed by `volocal-v3-q4_k_s`.

### 1.3 Download
- `ModelDownloader.spec(catalogKey:)` passes `url: e.download` on its sha256 path (the entry has a sha256, so that is the path it takes); entries without a download URL download from Hugging Face.
- The Hugging Face token is attached only to `https://huggingface.co` requests and dropped on a cross-host redirect (`HFClient.isTrusted`, the redirect delegate). One unit test covers a GitHub URL with a stored token: no `Authorization` header on the request, and none after a redirect to `objects.githubusercontent.com`.
- A paused download resumes through GitHub's redirect: the range request reaches the final URL. Proven by check 8 in section 3; `DownloadTransfer` is fixed if the check fails.

### 1.4 Mac server (`scripts/mac-llm-server.sh`)
- `MODEL_URL` the URL in 1.1, `FILE` `volocal-v3-Q4_K_S.gguf`, `FILE_SHA` the hash in 1.1. `PROJ_URL` `https://huggingface.co/bartowski/Qwen_Qwen3.5-2B-GGUF/resolve/main/mmproj-Qwen_Qwen3.5-2B-f16.gguf`, `PROJ_FILE` and `PROJ_SHA` as in 1.1. Each file is fetched from its own URL with `curl -fL -C -` and verified with `verify_sha`.
- Projector on by default. `VOLOCAL_LLM_GGUF` alone means no projector; `VOLOCAL_LLM_MMPROJ` selects one. The header comment and the `ensure_mmproj` comment name Volocal v3 as the model the default projector pairs with.
- `--jinja`, no `--chat-template`, alias `local` (`VOLOCAL_LLM_ALIAS`).
- The Ollama path's header comment and start message say it serves `qwen3:1.7b`, a different, untuned model, without pictures. `docs/ai/remote-server.md` says the same and describes the setup above.

### 1.5 Remote mode in the app
- Server type llama.cpp sends `chat_template_kwargs.enable_thinking: false`, `top_k`, `min_p` and `repeat_penalty` (`RemoteOpenAIProvider`).
- The `look` description in remote mode is the text in 1.7.
- The camera picture is sent in a user message after the tool result.

### 1.6 Tool calling
- `NativeToolCalling.calibratedThreshold = 0.35` and `memoryOnlyThreshold = 0.35`, with the doc comments (lines 30-32 and 40-45) citing the iPhone measurement in `call-calibration.json`. `threshold(for:)` returns `memoryOnlyThreshold` for memory alone and `openerThreshold` otherwise. The doc comment gives the new measurement's counts per set and the value each constant takes from it; `MemoryCallThresholdTests` asserts the recorded counts and the constants' values against the table. Both constants are 0.35 when the iPhone table shows every `memory` and `look` should-call row at or above it; a table that does not is reported to the user in one line with the lowest should-call row, before the constants are set.
- Measurement on the iPhone with the model loaded, `tool_debug look:true` for the look rows, `tool_decide {"texts": [...], "tools": [...]}` in batches of 12; counts are computed from the returned `p` against 0.35. Four runs:
  - `tools: ["look", "search_memory"]` over `memory-phrases.json` (core, calibration, heldout: `memory` and `none` rows);
  - `tools: ["look", "search_memory"]` over `tool-phrases.json` (`look` and `none` rows);
  - `tools: ["search_memory"]` over `memory-phrases.json`;
  - `tools: ["search_memory"]` over a `camera` set of 4 questions added to `memory-phrases.json` with `expect: "none"`: `what am I holding?`, `can you see this?`, `what color is this?`, `what do you see?` (the core look phrases of `tool-phrases.json`).
- `docs/ai/evidence/T04/call-calibration.json` (bundled into the test target by `project.yml`) holds this measurement: `model` `volocal-v3`, `memoryOnlyThreshold.value` and `calibratedThreshold.value`, `table` with sets `both-memory`, `both-look`, `memory`, `camera`, each row `{set, expect, p, text}`. `validation/t04.sh` reads `memoryOnlyThreshold.value` and `table.memory` from it; its step 6 uses the `none` row of the `memory` set with the highest `p`, whether or not it reaches the threshold.
- `validation/c04-lookup.sh` and `t04.sh` cite or read the threshold or the table: P5 takes the numbers they cite (`c04-lookup.sh` lines 187 and 189) from the new run's output and the rows they choose from the new table. Every check whose `# covers:` names `NativeToolCalling.swift`, `Volocal/Tools` or `call-calibration.json` (`t04.sh`, `t04-remote.sh`, `v04.sh` among them) re-runs.
- `MemoryCallThresholdTests` asserts, over that table at 0.35: every `memory` row in `both-memory` and `memory` calls, every `look` row in `both-look` calls, the recorded count of `none` rows at or above 0.35 per set, the recorded count of `camera` rows at or above 0.35, and that `threshold(for:)` returns 0.35 for `[search_memory]`, `[look]` and `[look, search_memory]`.
- `search_memory`: a `from` or `to` string that is not a readable day is treated as absent and the search runs. a `null` value is absent; a non-string value returns `MemoryToolText.badDate`, `from` after `to` returns `fromAfterTo`; a bad `limit`, a missing `query` and a failed search return their texts. In `VolocalTests/MemoryToolTests.swift` the cases `from: "last tuesday"` and `from: "2026-13-40"` (lines 174-175) search with no lower bound and no error; new cases cover `from: "last week"` returning hits and `to: "yesterday"` searching with no upper bound.
- Up to 4 calls in one turn (`CompactToolFormat.maxParallelCalls`), one result per call in order. 3 tool rounds per user message (`ToolLoop.maxRounds`). Tools may be offered in any order. A call has no mood tag and no spoken text and is never spoken.

### 1.7 Prompt and replies (EXACT text matches the training)
- System message: tools section from the template, blank line, persona, blank line, the user's rules and the memory block, the mood instruction.
- Default persona: `You are a friendly, natural conversational companion running on a desk device. Keep replies short (1 to 3 concise sentences). Never use markdown, bullet points, asterisks, or emojis because your words are spoken aloud.` A user's own persona replaces it.
- Mood instruction, one line. With `look` offered it starts `If the user wants you to look at something, read text aloud, describe or identify something, call the look tool first, with no mood tag. Otherwise begin every reply with`; with other tools `If a tool is needed to answer, call it first, with no mood tag. Otherwise begin every reply with`; with no tools `Begin every reply with`; then one space and `a mood tag [mood:NAME] (or [mood:NAME:3] for intensity 1-3) naming the most specific feeling behind it: proud, embarrassed, relieved, anxious, lonely, annoyed, amazed and shy are as valid as happy or sad. NAME is one of: neutral, attentive, thinking, curious, happy, joyful, excited, warm, love, relieved, proud, playful, silly, mischievous, smug, surprised, amazed, sad, disappointed, lonely, angry, annoyed, frustrated, scared, anxious, confused, skeptical, determined, embarrassed, shy, sleepy, tired, bored. Add a new tag mid-reply if your feeling changes.`
- `look` description: `Look through the phone camera at what is in front of the user right now, and read any text there. Call it when the user asks what you see, asks you to look at, read aloud, describe or identify something, or asks about something they hold, show or point at. Do not call it for facts, searches, or sayings like see you later.` Parameters: none. Result: one image, longest side 512 px, then `Here is the picture the camera just took. Answer the user from it; the picture is the result, so do not call the tool again.`
- Always-on camera frames, in the user message: `(these are your own camera frames, oldest first, newest last; answer from what you see in them) ` (trailing space), then 1 to 3 images oldest first at longest side 256 px, then the user's words.
- Past assistant replies are kept as written, mood tags included. Only the newest picture or set of frames stays as images; older ones are `(camera image)`. No `[mood:` prefill before the model has had the chance to call a tool. No history trim in the middle of a tool round. The automatic recall block is composed as `RecallBlock` composes it.
- Replies start with `[mood:NAME]` or `[mood:NAME:1]` to `[mood:NAME:3]`, may carry another tag mid-reply, and tags are never spoken. Stop at 160 tokens. Temperature 0.7, top-k 20, top-p 0.8, min-p 0, repeat penalty 1.0.

Lane P4 reads the code for every line of 1.5 and 1.7, records where it already matches, and changes the app wherever it differs. The text is never changed. It adds a test for any line that was not already covered by one.

### 1.8 Files that name the default model
Each of these names Volocal v3 (its id, filename, display name or path) wherever it names the default model; references to the Qwen3.5 architecture, template or tokenizer as such stay, since Volocal v3 is a Qwen3.5 model.

- App: `Volocal/Models/ModelCatalog.swift`, `Volocal/Tools/NativeToolCalling.swift`, `Volocal/Resources/model-catalog.json`, `Volocal/Resources/context-calibration.json`, `Volocal/Models/MemoryEstimator.swift`, `Volocal/Models/HFModels.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/Vision/CameraService.swift`, `Volocal/Vision/VisionContext.swift`, `Volocal.xcodeproj/project.pbxproj` (regenerated with `xcodegen generate`).
- Tests: `ChatTemplatesTests`, `CompactionStepTests`, `ContextBudgetModelTests`, `ContextJobTests`, `ContextProbeTests`, `ContextSizingTests`, `GGUFMetadataTests`, `HFClientTests`, `LlamaContextTests`, `LocalProviderTests`, `MemoryEstimatorTests`, `ModelCatalogTests`, `MoodTests`, `RemoteToolTests`, `SamplingParamsTests`, `VisionModelTests`. Every test names `threadedstack/volocal/volocal-v3-Q4_K_S.gguf` where it means the default model (`ContextSizingTests` line 35, `MemoryEstimatorTests` line 10, `VisionModelTests` lines 154, 167-200, 209-216, 229, 240 and 247-249 among them). In `VisionModelTests` the model file sits at `hf/threadedstack/volocal/volocal-v3-Q4_K_S.gguf` and the projector at `hf/bartowski/Qwen_Qwen3.5-2B-GGUF/mmproj-Qwen_Qwen3.5-2B-f16.gguf`, so pairing comes from the catalog `mmproj` (`LocalModelStore.pairProjector`), and the tests at lines 167-200 assert `mmprojSizeBytes == 668_227_136` from it. The delete-cascade test (lines 205-222) deletes the one Volocal v3 file and asserts that `hf/threadedstack/volocal` and the projector under `hf/bartowski/Qwen_Qwen3.5-2B-GGUF` are both pruned. The fixture `VolocalTests/Resources/hf-trees/bartowski_Qwen_Qwen3.5-2B-GGUF.json` is a projector-only tree holding that repo's two projector files; `VisionModelTests` lines 32 and 41-47 pair `volocal-v3-Q4_K_S.gguf` with the F16 projector from it and check the projector's size and sha256 against the catalog; line 32 loops over `volocal-v3-Q4_K_S.gguf` alone, line 36 uses a generic bf16 filename, and line 57 asserts `HFParse.precision` on an unsloth filename. The `VisionModelTests` catalog test (lines 94-101) asserts that Volocal v3 carries the projector and no other entry does. The `projectorSpec` test (lines 83-88) and the HF-browser download test (lines 279-296) use `unsloth_Qwen3.5-0.8B-GGUF.json`, its `Q4_K_M` model file and `mmproj-F16.gguf`, with the projector name and size assertions taking that projector's values; the live test in `HFClientTests` (line 117) lists `unsloth/Qwen3.5-0.8B-GGUF`.
- Validation and scripts: `validation/c01.sh`, `c04-lookup.sh`, `ctx1.sh`, `d02.sh`, `d03.sh`, `d05.sh`, `p01.sh`, `t04.sh`, `v01.sh`, `v02.sh`, `v04.sh`, `v05.sh`, `scope.json`, `scripts/build-catalog.py`, `scripts/mac-llm-server.sh`, `scripts/mood-compliance.sh`, `scripts/c01-model.py`, `scripts/c01-keys.json`, `scripts/c01-times.json`, `scripts/c02-model.py`, `scripts/fixtures/recall-wording.py`. Pass fingerprints under `validation/passes/` are regenerated by `scripts/checks.py` when the checks run.
- Docs: `README.md`, `fastlane/metadata/en-US/description.txt`, `docs/ai/initial-spec.md`, `docs/ai/plan.md`, `docs/ai/context-plan.md`, `docs/ai/gaps.md`, `docs/ai/remote-server.md`.

## 2. Plan

Lanes are worktrees from `scripts/lane.sh create`, one agent each, all started together. Each lane: code, adversarial review with every change traced to section 1, fix, `scripts/review.sh pass`, its tests once, `scripts/lane.sh integrate`. A 30-minute merge watchdog runs throughout.

| Lane | Scope | Depends on |
|---|---|---|
| P1 `model` | 1.2, 1.3, 1.8: catalog, download, build script, `est_probe` on the iPhone, files in 1.8 | nothing |
| P2 `server` | 1.4 | nothing |
| P3 `memdate` | 1.6 `search_memory` dates and its tests | nothing |
| P4 `align` | 1.5 and 1.7 | nothing |
| P5 `thresholds` | 1.6 thresholds: `tool_decide` on the iPhone, `call-calibration.json`, `MemoryCallThresholdTests`, the two constants | P1 merged |

After P1 to P5 merge: `scripts/test-changed.sh --gate` and `scripts/validate-changed.sh --gate` on main, one iPhone run.

## 3. iPhone check, once, on gated main

Device, then remote mode against the Mac server (Remote settings: server type llama.cpp, model `local`) for 1 to 6:

1. Camera on, "What am I holding?": `look`, then a description of the picture.
2. "I just got the job!": spoken reply, fitting face, no tool call.
3. Automatic recall off, a saved fact outside the live conversation, "Do you remember my dog's name?": `search_memory`, then the name.
4. The same question with nothing saved: it says it does not know and invents no name.
5. Automatic recall on: a question about a saved fact is answered correctly.
6. "What was the name of that restaurant I mentioned last week?" finds the saved restaurant.
7. Device: a 10-minute conversation using both tools without running out of memory; speed and peak memory recorded.

   Result (iPhone 13 Pro Max, local Volocal v3, real front camera, automatic recall off, 8 saved exchanges outside the live window; `docs/ai/evidence/V3SWITCH/conversation.json`): 31 turns in 637 s, `look` called on 11 of 11 camera turns, `search_memory` called on 3 of 10 memory questions (all 3 answered from the result; the other 7 were answered without the tool), the app stayed on its launch (no jetsam), no turn errored. Peak `phys_footprint` 1680 MB (1600 MB at the first turn; ceiling 4096 MB).

   | Turn kind | Turns | First token, median (min to max) | Tokens/s, median (min to max) |
   |---|---|---|---|
   | camera (`look`) | 11 | 17.0 s (3.2 to 26.4 s) | 3.0 (1.9 to 11.9) |
   | memory question | 10 | 6.4 s (5.3 to 10.9 s) | 3.9 (3.3 to 11.4) |
   | plain chat | 10 | 2.0 s (0.9 to 2.9 s) | 6.7 (4.6 to 10.4) |

   Speed fell over the run (first camera turn 3.2 s / 11.9 tokens/s, later ones 13 to 26 s / 2 to 3 tokens/s) as the phone warmed; footprint grew about 80 MB over the 10 minutes.
8. Fresh install: the model and projector download, the hash check passes, the model loads; a paused download resumes.
9. The server stops during remote mode: the app falls back to Volocal v3 on the device.

   Result (`docs/ai/evidence/V3SWITCH/fallback.json`): mode remote-preferred with local fallback, llama.cpp, model `local`, `http://100.119.72.125:8080/v1`. Server running: route `remote`, model `local`. After `scripts/mac-llm-server.sh stop` mid-session: route `local` (`local(fallback)`), model `volocal-v3-Q4_K_S.gguf`, a normal reply. LLM mode and remote settings restored to local only.

## 4. Done when
- A fresh install uses Volocal v3 by default with no manual step.
- `scripts/mac-llm-server.sh start` serves Volocal v3 with pictures working.
- Thresholds measured on the iPhone; `search_memory` ignores unreadable dates.
- Every check in section 3 passes and the affected tests pass on the iPhone.
