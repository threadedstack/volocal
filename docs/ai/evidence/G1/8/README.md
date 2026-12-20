# G1 #8: backgrounding mid-speech no longer produces TTS "speak failed"

## Root cause (reproduced on the iPhone before the fix)
Volocal has no background modes, so the OS suspends it and revokes GPU/ANE access once another app is in front. PocketTTS runs on CoreML, and its in-flight synthesis threw. The pre-fix run launched Preferences mid-speech with `devicectl`; the log (`G1-8-prefix-device.log`, `G1-8-prefix-failure.txt`) shows:
`ERROR [tts] speak failed: Unable to compute the prediction using a neural network model ... (error code: -1).`
The pipeline kept going afterwards and spoke the next queued sentences.

## Fix
- `TTSManager` (Volocal/TTS/TTSManager.swift) observes willResignActive, didEnterBackground, willEnterForeground and didBecomeActive.
  - On resign or background: sets `isInactive`, cancels the in-flight synthesis, stops playback and calls `onInterrupted`.
  - `speak()` is refused while inactive (counted in `suppressedCount`, no error).
  - An error thrown by a task that was cancelled or inactive is logged as `[tts] speak aborted` and is not published as `error`. A genuine failure while active still sets `error` and logs `speak failed`.
- `VoicePipeline` wires `ttsManager.onInterrupted` to `interrupt()`, so the rest of the turn (LLM, sentence queue) is dropped too.
- `LocalLlamaProvider` also clears its backgrounded state on willEnterForeground. Found during the device run: a scene that never reached `active` (a system overlay was holding it at foreground-inactive) never received didBecomeActive, so every later turn was skipped with `reason=backgrounded`.
- Harness: `tts_speak` command and `tts` state (failureCount, suppressedCount, resignCount, appState).

## Unit tests (on the iPhone)
`scripts/device.sh test -only-testing:VolocalTests`: 319 tests, 0 failures (`G1-8-unit-tests.log`). New: `TTSBackgroundTests` (4) and `TTSBackgroundEnterTests` (1): speak while inactive is suppressed and is not a failure; a real failure while active still surfaces; resign while speaking fires `onInterrupted` once and stops; a failure that lands after resign is not counted; background without a resign blocks TTS and foreground restores it.

## Device runs (real OS-driven background mid-speech)
Commands: `inject_transcript` ("Tell me a long story about a dragon ..."), wait 7 s or 16 s, `xcrun devicectl device process launch com.apple.Preferences`, wait 10 s, relaunch `com.threadedstack.volocal`, then `reset_chat` and a normal turn (`inject_transcript` + `wait_turn`). Log: `G1-8-postfix-device.log`.
- Both runs: `[tts] enter_background`, `[tts] resign_active wasSpeaking=true`, `[turn] end reason=interrupted`, then `[llm.local] reload` and `[tts] become_active` on return.
- `speak failed` count in the post-fix launch log: 0 (pre-fix: 1 in a single run).
- After each return the next turn completes normally (`post-bg-turn-*.json`: "[mood:joyful] Hello there! Did you know ..."), with TTS speaking it (`speak start: "Hello there!"` ...). `state-final-*.json`: `failureCount` 0, `error` empty.

## Caveat, recorded honestly
During these runs the phone had a system overlay that kept the scene at foreground-inactive (`applicationState=inactive`), so the OS sent didEnterBackground but not willResignActive in some transitions. That is why the background and foreground notifications are handled too. This is the same condition that blocks rows 4 and 5 (no way to tap the phone). The fix handles both paths, and the unit tests cover resign-only and background-only.
