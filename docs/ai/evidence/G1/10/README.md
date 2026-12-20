# G1 #10: multi-byte replies and the token-piece retry branch

Row: "No test forces a multi-byte model reply or the 128-byte token-piece retry branch; emoji device run not repeated."

## Changes
- `LlamaContext.pieceBytes(_:_:initialCapacity:)`: the token-to-piece conversion (128-byte buffer, retry with the exact size llama reports) is now a static function that `completionLoop` calls. Production behaviour is the same (capacity 128). The initial capacity is a parameter so tests can force the retry.
- `LlamaContext.pieces(of:initialCapacity:)` and `scanVocabPieces()`: test hooks that return the real tokenizer's raw pieces, and that walk the whole vocabulary.
- `VolocalTests/LlamaContextTests.swift`, four new tests that run on the iPhone against the real Qwen3.5-2B GGUF:
  1. `testRealTokenPiecesSplitMultiByteAndReassemble`: emoji, ZWJ and skin-tone sequences, CJK, Hangul and accents. The pieces concatenate to the original bytes. Some individual pieces are invalid UTF-8 on their own. `Utf8StreamDecoder` reassembles the text exactly, with 0 U+FFFD, at chunkings 1, 2, 3 and 1000.
  2. `testPieceRetryBranchForcedAndIdentical`: a 1-byte first buffer forces the retry branch. The pieces are identical to the 128-byte path.
  3. `testWholeVocabularyPiecesIdenticalWithRetry`: all 248320 vocabulary tokens give identical bytes with and without the retry.
  4. `testModelReplyWithEmojiAndCJKHasNoReplacementChars`: the live sampling loop is made to reply with multi-byte text. It has no U+FFFD.

## Commands
- `scripts/device.sh test -only-testing:VolocalTests/LlamaContextTests` -> 19 tests, 0 failures, TEST SUCCEEDED (`G1-10-test.log`).
- `scripts/device.sh pull Documents/g1-10-results.txt ...` (`G1-10-results.txt`).
- `scripts/device.sh deploy`, then `inject_transcript` with emoji and CJK prompts, then `state` and `shot` (`G1-10-state.json`, `G1-10-emoji.png`).

## Results (`G1-10-results.txt`)
- Model reply through the real loop: `😀 café 你好 🧑🏽‍🚀`. 15 pieces, 11 of them split multi-byte pieces, decoded exactly.
- Retry branch: 17 of 26 pieces took the retry path, and the output is identical.
- Tokenization of the sample: 13 of 26 pieces are incomplete UTF-8 on their own.
- Vocabulary scan: 248320 tokens, max piece 128 bytes, 0 pieces over 128, 0 mismatches. The Qwen vocabulary has no piece that naturally exceeds 128 bytes. The retry branch is therefore proved by forcing it with a small initial buffer, and it is the identical code path that a larger piece would take.
- Emoji device run in the app (`G1-10-state.json`, `G1-10-emoji.png`): the assistant reply `... 😊🎉❤️ ¡Hola! こんにちは! 你好!` is kept intact in history and the UI. `replacementCharCount` is 0. `lastTTSInput` is `你好!`. The screenshot shows every glyph rendered.
- Not caught: the model did not follow "Reply with exactly: ... 😀 café 你好 🚀" in the app and gave a generic greeting. The emoji and CJK replies came from the other two prompts. The exact-text case is covered by test 4.

## Why this closes the row
A real multi-byte model reply, the retry branch and an emoji device run are each exercised on the phone with real model output, and each has an automated assertion.
