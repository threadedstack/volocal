# A03 Utf8StreamDecoder: evidence

Validated on the iPhone 13 Pro Max (Qwen3.5-2B default model).

## Changes
- `Volocal/LLM/Utf8StreamDecoder.swift`: `Utf8StreamDecoder` (holds incomplete trailing bytes, one U+FFFD per maximal invalid subpart, `flush()`), `TTSText.normalize`.
- `LlamaContext.completionLoop` now returns raw piece bytes `[UInt8]?` (also retries with a larger buffer when a piece exceeds 128 bytes).
- `LLMManager`: `isASCII` filter and per-token hex debug log removed; emits only complete scalars; flushes the decoder at natural end.
- `TTSManager.speak` normalizes text for PocketTTS and logs `[tts.in] raw=... normalized=...`; UI/history keep the original glyphs.
- Harness: `token_stream_test{text,chunking}`; `state.pipeline.lastAssistant` and `lastTTSInput`.
- Tests: `VolocalTests/Utf8StreamDecoderTests.swift` (14 tests; includes a 300-case random-bytes equivalence check against the stdlib decoder). `LlamaContextTests.drain` updated for bytes.

## Results
1. `device.sh test -only-testing:VolocalTests/Utf8StreamDecoderTests`: 14 tests, 0 failures. Full suite: 83 tests, 0 failures (the scheme reports TEST FAILED only because the UI-test runner cannot enable automation mode, same as A02a).
2. `token_stream_test {"text":"don’t — café 😀 你好","chunking":[1,2,3]}` -> `equal:true, replacements:0` (`A03-token-stream.json`).
3. `inject_transcript "Reply with exactly: It’s a café — naïve."` -> `pipeline.lastAssistant = "It’s a café — naïve."` (`A03-state.json`), screenshot `A03-transcript.png` shows the glyphs intact in the UI. Log: `[tts.in] raw="It’s a café — naïve." normalized="It's a café - naïve."`.
4. Model-generated emoji: reply `Hey there! 😊❤️ I'm ready...` kept in history while `lastTTSInput` has the emoji stripped (`A03-state-emoji.json`). No U+FFFD in the log.

## Deviations
- Plan's example `normalized="It's a café - naive."` drops the diaeresis; the Design says "keep accents", so `naïve` is kept (only quotes, dashes, ellipsis, emoji, markdown `*`/backtick are changed). Accents are TTS-safe per the design text.

## Review fixes
1. SentenceBuffer could not split CJK / unspaced text (major) - REAL. Added 。！？；：…｡ as boundaries (no following space needed), forced split now falls back to a Character boundary at maxChars and loops until under the limit. Test `testSentenceBufferCJKAndUnspaced`.
2. U+FFFD evidence (minor) - partly real. Added `pipeline.replacementCharCount` (U+FFFD count over history) to the state dump; re-run shows 0 (`A03-state-review.json`). Byte-level decoder is covered by the random-bytes-vs-stdlib test and chunking tests; the model-dependent retry branch stays covered by the on-device transcript runs.
3. normalize edge cases (minor) - REAL. Space before punctuation collapsed ("Great job!"), U+20E3 stripped, ™/ℹ kept, `[tts.in]` now logged before the empty guard plus a skip line.
4. Plan/spec traceability (minor) - REAL. Plan evidence line now says `naïve`, notes lastTTSInput is last sentence only; raw text logging is DEBUG-only (release logs char counts).

Re-validated on the iPhone: 85 tests, 0 failures; inject_transcript gives lastAssistant `It’s a café — naïve.`, lastTTSInput `It's a café - naïve.`, replacementCharCount 0.
