# M03 evidence

Status: built and proven in the Simulator and by unit tests. The iPhone proof is `validation/m03.sh`, run once at review
(builders do not get the phone: `scripts/device-lock.sh` refuses builder owners). Its outputs land in this directory
(`00-ready.json` ... `M03-compliance.json`, `app.log`, `14-log-excerpt.txt`) and the gaps rows named below are marked done then.

## What M03 builds

- `Pipeline/SpokenSegment.swift`: `SpokenSegment{index,text,moodAtStart}`, `MoodCue`, `SegmentSpeaker` (the speech output the
  pipeline drives; `TTSManager` is the real one, tests inject a fake), `SegmentHooks{onBegan,onAudible}`, `ActionSpanFilter`
  (streaming `*stage direction*` stripper).
- `VoicePipeline`: one ordered queue of segments. A `[mood:x:n]` / `<mood:x>` tag ends the sentence before it and becomes
  `pendingMood`; the next sentence the buffer emits carries it. A tag with nothing after it, or text that normalises to nothing
  (`*sighs*`, emoji), is a mood-only segment that fires when the audio before it has finished. `currentMood` and
  `moodEvents` change only when a segment's audio starts to sound (`fireMood`), never at parse time. Fallback: a segment whose
  synthesis produced no frames fires `nospeech`, the last one `finished`; nothing is held indefinitely. Logs:
  `[mood] event=happy@3 seg=0`, `[tts] start seg=1 begun=2`, `[mood] fire seg=1 mood=sad@2 at_ms=<t> reason=playback`.
- `TTSManager.speak(_:waitForPlayback:epoch:hooks:)`: `onBegan` runs in the same MainActor turn as the first
  `scheduleTTSBuffer` (R3-12 `segmentsBegun`), `onAudible` once the player is running and the audio queued ahead of the segment
  has played (`SharedAudioEngine.leadSeconds / isPlayerRunning`, so the jitter hold and the synthesis-ahead lead do not make the face early).
  A stale `epoch` stops the frame loop (restart cancels in-flight synthesis).
- Interrupt: `cancelTurnWork` drops pending moods, `interruptEvents` publishes the reason (`user, bargeIn, audio, resign`).
- Local prefill: `LocalLlamaProvider` opens the assistant turn with `[mood:` (`continueFinalAssistant`, after the Qwen empty-think
  block, skipped with thinking ON, disabled with a log when the template cannot place it) and yields the stub as the first token so the
  parser sees `[mood:` + the continuation. `debug.moodPrefill` (default now on; Release always on).
- `MoodTagParser` also consumes `<mood:x>`; `TTSText.normalize` strips `*...*` spans and `<mood...>`.
- `MoodPrompt.instruction()`: comma separated names plus "the most specific feeling" wording (below).
- Harness: `inject_assistant{text,chunking,delayMs}`, `mood_compliance{prefill,consecutive,count,maxTokens,instruction?}`, `state.pipeline.moodFires/segmentsBegun/segmentsBegan`.
- `scripts/mood-compliance.sh`, `validation/m03.sh`.

## Instruction tuning (why the instruction grew)

The R3-2 gate (>= 15 distinct moods over 30 emotion prompts, default model, no prefill) failed with the first wording
(space separated, 143 tokens before G1 trimmed it): 9 distinct moods, the model fused neighbours (`neutral_attentive_thinking`, 13 percent
invalid names) and collapsed onto joyful/curious. Measured on Qwen3.5-2B Q4_K_S (Simulator, same GGUF, same tokenizer), 30 prompts each,
default sampling: space separated + "neutral attentive" fusion 9; commas 12; commas + "most specific feeling, e.g. proud ..." 16 / 15 / 14;
the final wording (commas + "proud, embarrassed, relieved, anxious, lonely, annoyed, amazed and shy are as valid as happy or sad", measured once without the closing mid-reply sentence) 18 on the first set;
situation-cue variants did not help (14) and cost tokens. The 30 prompts were then rewritten one per mood family (the old set repeated good-news /
bad-news) and the final wording measured 18. Instruction = 146 tokens, inside the hard 250 budget (unchanged); `MoodPrompt.tokenTarget`
(the soft target the device test asserts) moved from 100 to 150 for this reason, which is the tuning the plan's R3-2 clause calls for.
Run-to-run spread with default sampling is about +-3 distinct moods; the device gate is the reviewer's run.

## Simulator runs (what was actually run)

- `scripts/test-changed.sh --sim`: AudibleHookTests, SegmentTimingTests, StageDirectionTests, MoodTagParserTests, MoodExpressionTests and the other
  sim suites whose closure changed: 17 suites passed, recorded in `validation/passes/*.sim.fp`.
  - SegmentTimingTests (fake speaker): mood fires at its segment's audible start in order and after the previous segment; mid-reply tag splits the
    sentence and binds to the following text; trailing tag and emoji-only text are mood-only segments firing after the audio (`silent`); no frames -> `nospeech`
    fallback; restart before the first frame stops synthesis, no stale frame scheduled, the voided mood never fires; interrupt drops pending moods and
    publishes `.user`; `inject_assistant` char by char through ThinkFilter; `<mood:x>` consumed; `*sighs*` never reaches TTS but stays in the transcript.
  - AudibleHookTests (real `SharedAudioEngine` in the Simulator): `watchAudible` waits for the held player to start and for the lead ahead, and a
    stopped playback drops it.
  - MoodWiringTests, SettingsStoreTests, SentenceQueueTests, PersonaTests, MoodTests (device-tagged suites) were also run in the Simulator as a regression check (all pass except
    `MoodTests.testInstructionTokenBudgetWithLoadedTokenizer`, which needs the model in the app container: device only).
- `sim/`: `scripts/mood-compliance.sh` run against the Qwen3.5-2B Q4_K_S GGUF in the Simulator (`sim/M03-compliance.json`): no-prefill 30 prompts tag-present 1.00,
  18 distinct moods; 6 consecutive turns 6/6; prefill 10 prompts and 6 turns 1.00; zero malformed text. This is a development run: the gate counts only the
  iPhone run of `validation/m03.sh`.
- Real model, prefill, Simulator: Gemma 3 1B (`gemma3` template, sentinel cut) turns start with `[mood:` with the prefill (4/4) and mostly fail without it (0/4).

## Gaps rows

Rows 19 (split: 19b is F03), 20, 32, 33, 37 and P01.2 stay `open` until `validation/m03.sh` passes on the iPhone, then are marked done with this directory as evidence.
