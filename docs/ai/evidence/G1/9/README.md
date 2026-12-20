# G1 #9: real OS-driven background / interruption / route change

Row: interruption, route change and resign-active were validated only by simulation; do a real OS-driven background/foreground (another app launched via devicectl) mid-decode and mid-speech.

## Tooling added
- `Tools/Interrupter` (target `VolocalInterrupter`, `com.threadedstack.volocal.interrupter`): launched with `devicectl device process launch`, it takes the foreground and plays a non-mixable `.playback` tone, so the OS itself delivers `AVAudioSession.interruptionNotification` to Volocal.
- Harness command `route_override` (`port`: `receiver` | `restore` | `speaker` | `none`): changes the session category so the OS moves the output Speaker <-> Receiver and posts the route/config notifications itself (nothing is posted by the harness). Engine now logs ignored route notifications too.

## Real bugs the real run found (the simulations had hidden them)
Pre-fix run (`G1-9-prefix-runB.log`, `G1-9-runB-excerpt.txt`): a long no-punctuation reply (so no TTS, pure decode), launch Preferences mid-decode. The OS sent didEnterBackground with no willResignActive, so the LLM was never aborted: `[llm.gen] decode_failed rc=-3`, the turn ended "complete" with a truncated reply, and after returning EVERY later turn failed (`[llm.prefill] decode_failed rc=-3`, `Token decode failed`): the Metal context was dead for good.

## Fixes
- `LocalLlamaProvider`: didEnterBackground now also aborts (same path as resign: sticky abort, wait for the in-flight decode, report interrupted).
- `LlamaCancelState.markFailed/hasFailed` records a real decode failure; `LocalLlamaProvider.rebuildContextIfFailed()` recreates the context (same weights/options, no `stopGeneration`) at the start of the next turn and on becoming active.
- Unit tests on the iPhone, `VolocalTests/LLMBackgroundTests` (3): failure flag; background-without-resign aborts and foreground restores; a context marked failed is rebuilt and the next turn generates. Full `VolocalTests`: 322 tests, 0 failures (`G1-9-unit-tests.log`).

## Device results after the fix (excerpts are filtered from the app logs)
- Background mid-decode (Preferences, `postB1/postB2-excerpt.txt`): `[llm.gen] resign_active ... generating=true`, `[turn] end reason=interrupted`, `done reason=cancel`; no `decode_failed`; after returning, the next turn completes (`reason=eog`, `*-nextturn.json` ok:true, screenshot `G1-9-postB2-final.png`: reply shown, Listening).
- Same with the Interrupter app mid-decode (`intStory1-excerpt.txt`, 3 runs, `generating=true`, tokens 40-55, cancelled) and recovery each time.
- Real audio interruption by another app (`G1-9-run1-interruption-middecode.log`, `intDecode-excerpt.txt`): `[audio] interruption began` -> turn interrupted -> after return `interruption ended restarted=true`, `pipeline recovered ok=true`, next turn works. The OS only delivers the interruption when Volocal's engine is live when the other app activates, so it occurred in 2 of the runs; the others show the resign path.
- Mid-speech background was already proven in G1 #8 (same OS mechanism).
- Real route change (`G1-9-route-*.json`): Speaker -> Receiver and back, in processing and in speaking state: routeBefore/After change as the OS reports, `restarts:1`, engine running, state interrupted -> idle, followed by a normal turn (`G1-9-route-final.png`: "Say hi in four words." answered, Listening). Hardware headphone/Bluetooth unplug cannot be produced without hardware; the Speaker/Receiver change goes through the same OS notifications and the same recovery path (`config-change` restart).

## Why this closes the row
Real OS-driven backgrounding mid-decode, a real OS audio interruption, and a real route change were all run on the iPhone; the failure they exposed was fixed and re-proven, with unit tests on the device.
