# AU01 evidence: input RMS tap, pooled STT buffers

iPhone 13 Pro Max, DEBUG build, models already on device.

## Built
- `Audio/AudioLevels.swift`: `AudioLevels` (try-lock writer, dB mapping, callback-interval stats), `AudioBufferPool` (format-keyed, 12 slots, free-list), `PooledAudio` (slot returned in `deinit`).
- `Audio/SharedAudioEngine.swift`: `AudioBridge.ingest` (RMS per ~20 ms sub-block before any copy, sample-time stamps, ~85 ms STT chunk aggregation, drop-newest + counters), pool rebuilt on every tap install, `AVAudioSinkNode` mic input, preferred IO buffer/sample rate with `[audio.in] io preferred_ms= actual_ms=` log, periodic `[audio.in] interval_ms=` log.
- STT stream now carries `PooledAudio`; `[stt] eou text=` log; harness `audio_levels` extended; `scripts/say-to-phone.sh`, `scripts/make-utterance.sh`.
- Tests: `VolocalTests/AudioLevelsTests.swift` (15): RMS sine/silence/clipping, dB mapping, update interval <= 50 ms for 1024@48k and 1024@16k (VP), pool >= 12 / drop newest / format keying / rebuild on format change, stalled-consumer integrity (500 ms stall, sequence-stamped content), aggregation contiguity, oversize callback.

## Results
| Criterion | Result | File |
|---|---|---|
| Unit tests on device | AudioLevelsTests 15/15, SentenceQueueTests 18/18; full VolocalTests: 290/290 on first run; a later run had 1 failure in `LocalProviderTests.testLateSwapRaceNeverHoldsTwoContextsAndNewestWins` (LLM swap timing, unrelated), the suite passed 22/22 twice in isolation | `full-suite-summary.txt` |
| inputPeak/inputIdle >= 5 (say from Mac speaker during recording) | 144x (peak RMS 0.0526 vs idle 0.00036) | `AU01-levels.json` |
| inputUpdateIntervalMs <= 50 | 11.0 ms p95 callback interval (mean 10.0, max 19.4); level step 10 ms; 100 updates/s | `AU01-levels.json` |
| poolFormat matches tap format | `48000Hz/1ch/f32 x12x8192` vs `tapFormat 48000Hz/1ch` | `AU01-levels.json` |
| drops = 0 | drops 0, streamDrops 0 in all runs, incl. across a simulated route change while listening (`poolRebuilds` incremented, taps 100/s recovered, `tapRateRecovered:true`) | `AU01-levels-after-route.json`, `AU01-route-change.json` |
| `[audio.in] interval_ms=` log | `interval_ms=10.0 p95=10.9 max=11.4 ... drops=0 stream_drops=0` | `AU01-log-excerpt.txt` |
| STT still deterministic via `inject_audio` | `[stt] eou text=hello there this is a test of the speech pipeline`, replied by the LLM (screenshot) | `AU01-log-excerpt.txt`, `AU01-listening.png` |

Commands: `scripts/device.sh test -only-testing:VolocalTests/AudioLevelsTests`, `deploy`, `cmd toggle_listening`, `cmd audio_levels '{"sampleMs":6000,"intervalMs":50}'` while `scripts/say-to-phone.sh "Hello there, testing the microphone level. ..."` ran, `cmd inject_audio '{"path":"au01-hello.aiff"}'` (AIFF from `make-utterance.sh --gap-ms 300`), `cmd simulate_route_change`.

## Deviations (also in plan.md under AU01)
- `installTap` on the VP input node (hint 1024, or behind a muted mixer) was measured delivering 4800-frame blocks at 10/s, so it can never meet 50 ms. The mic uses `AVAudioSinkNode` (10 ms callbacks). Plan's "1024-frame tap" is therefore not used.
- STT receives ~85 ms aggregated chunks to keep the old stall tolerance with `.bufferingNewest(8)`; metering stays per callback.
- Idle baseline in the recording is the 20th percentile of raw RMS over the window.
- R3-16: `preferredIOBufferMs` 10 and 48 kHz are honoured by the OS here, so the 50 ms target applies and is met.

## Review fixes
| Finding | Verdict | Resolution |
|---|---|---|
| Render thread allocates and takes several locks (major) | Real | `AudioBridge.ingest(abl:...)` now works on the sink's `AudioBufferList` directly: no per-callback `AVAudioPCMBuffer` wrapper. Pool check, accumulator append and the ship decision happen under ONE `withLockIfAvailable`; if a MainActor reader holds the lock the STT step of that 10 ms callback is skipped and counted (`lockMisses`, 0 in every run). The stream yield happens outside the lock. Remaining allocation: one `PooledAudio` + `AsyncStream.yield` per ~85 ms chunk (12/s), documented in the code. The pool free-list keeps its own nanosecond lock. |
| Accumulator not cleared on stop/mute (minor) | Real | `micMuted.didSet` and `endInputCapture` call `clearAccumulator()`. All accumulator access is now inside the single lock, so the unlocked read-modify-write is gone. New test `testMuteAndClearDiscardPartialChunk`. |
| No evidence for live mic to STT (major) | Real | Mac speech via `say-to-phone.sh` through the real mic path: `[stt] eou text=hello there this is a test of the speech pipeline` (`AU01-rf-live-mic-stt.txt`, no `inject_audio`). FluidAudio `StreamingEouAsrManager.process(audioBuffer:)` converts to a Swift `[Float]` via `audioConverter.resampleBuffer` before returning, so it keeps no reference to the slot; the loop also holds the `PooledAudio` across the awaited call. Route-change JSON (`AU01-rf-route-change.json`) now includes `drops`, `streamDrops`, `lockMisses`, `poolRebuilds`: all 0 drops, pool rebuilt, 100 taps/s recovered. |
| Idle baseline from the same recording (minor) | Real | `audio_levels` accepts `idleRMS` from a dedicated quiet recording (`AU01-rf-idle.json`, mean idle floor 0.000232) and reports `inputPeakOverDedicatedIdle`: 227x (peak 0.0527) in `AU01-rf-live.json`. |
| Full suite not clean; 16 kHz untested on hardware (minor) | Suite: real, now closed. 16 kHz: acknowledged | Two consecutive full `VolocalTests` runs: 293/293, 0 failures (`AU01-rf-full-suite-run1.log`, `run2.log`). The earlier late-swap failure did not recur; it is an LLM swap timing test outside the audio path. The real Bluetooth HFP 16 kHz route is NOT validated on hardware (no BT device); only the 16 kHz unit tests (update interval, pool rebuild) and the simulated route change cover it. |
