# The companion voice: spec and plan

Status: direction chosen by the user from audible prototypes (2026-12-28/29); plan reviewed (seven adversarial passes,
2026-12-29), awaiting the user's go. Build starts on the user's go. `docs/ai/initial-spec.md` is updated with these decisions when the work
merges.

## 1. What the user chose

Prototypes were rendered offline through the same PocketTTS CoreML engine and the same `AVAudioEngine` nodes the
iPhone uses (listening page: Volocal Voice Lab, rounds 1 and 2; prototype source `fx.swift`, recipes `20-hybrid-dry`
and `33-breathing-deep`). The user's choices:

- Base treatment: **"hybrid, no reverb"** (`20-hybrid-dry`): a short comb resonance (the "metal halo") and a little channel
  vocoder, no reverb at all, on a voice lifted 150 cents. (The prototype's second voice a fifth higher is not part of the voice:
  the user does not want it.)
- Default behaviour: **"breathing deep"** (`33-breathing-deep`): the two effect amounts swell from zero to a peak on
  their own sine waves, each wave's speed itself drifting, so the two effects arrive together and apart and the voice moves
  between almost natural and clearly synthetic. Without breathing, the fixed hybrid is the sound.
- No base-voice preference: `alba` stays the default voice. The effect applies to whichever voice is selected, so the
  other voices stay selectable as today.

The numbers in section 2 are the prototype's and are the authority; the words above only name them.

## 2. Spec

### 2.1 Signal path

```
player ─ CompanionStage (AU) ─ time-pitch (rate = speed, pitch = +150 c) ─ EQ ─ LoudnessStage (AU) ─ main mixer
```

**EQ** (`AVAudioUnitEQ`, 3 bands, the prototype's `hybridGraph`, no global gain):

| band | type | frequency | bandwidth | gain |
|---|---|---|---|---|
| 1 | highPass | 110 Hz | 0.7 | 0 |
| 2 | parametric | 4 kHz | 1.0 | +2.5 dB |
| 3 | highShelf | 9 kHz | 0.7 | +1.5 dB |

With the effect off: pitch = 0, every EQ band `bypass = true`, `CompanionStage` copies input to output. The nodes stay
connected; nothing is rebuilt on toggle. The loudness stage (2.5) is always in the path.

### 2.2 `CompanionStage` (mono, 24 kHz)

Per sample, `x` the dry voice:

| Part | Definition | Fixed amount | Breathing peak |
|---|---|---|---|
| Comb | delay 5 ms (120 samples), feedback 0.15: wet = `buf[w]`; then `buf[w] = x + buf[w]·0.15`, `w` advances | 0.15 | 0.30 |
| Vocoder | 16 band-pass biquads (Q 6, constant-skirt form) log-spaced 150 Hz to 7.5 kHz on the voice and on a sawtooth carrier at 110 Hz (`2·(φ − ⌊φ + 0.5⌋)`); per band an envelope follower (attack 5 ms, release 30 ms) scales the carrier band; the sum is scaled by `min(rms_x / max(rms_sum, 1e-4), 16)` where both RMS values are per-sample one-pole averages of the squared signal with a 1 s time constant, both seeded with the first sample's square (the prototype's global level match is 5.6x on speech, so a cap of 4 would sit below the approved sound; 16 only guards the first moments after silence) | 0.12 | 0.30 |
| Pass-through | the dry voice above 4 kHz (`x` minus a 2nd-order Butterworth low-pass of `x` at 4 kHz) added at the **peak** vocoder amount (0.12 fixed, 0.30 breathing), constant in time, as in the prototype | | |
| Mix | `y = x·(1 − a_comb − a_voc) + comb·a_comb + voc·a_voc + passthrough` | | |

Every state update is per sample, so the output does not depend on the render buffer size.

### 2.3 Breathing

Breathing on: `a_k(t) = peak_k · (0.5 + 0.5·sin φ_k(t))`, `φ_k(0) = φ_k0`, `dφ_k/dt = 2π · f_k · (1 + 0.7·sin(2π·g_k·t))`:

| k | f_k (Hz) | g_k (Hz) | φ_k0 (rad) |
|---|---|---|---|
| comb | 0.25 | 0.050 | 0 |
| vocoder | 0.18 | 0.035 | 2.1 |

(the prototype's values: `driftHz` 0.05 × 1 and 0.7). `t` is **speech time**, counted per sample: a sample at or
above 1e-4 in magnitude, or within 100 ms after one, advances `t` by one sample; other samples do not. A pause between
sentences therefore does not jump the effect. Breathing off: the fixed amounts (2.2).

**State.** `CompanionStage` integrates both phases per sample from the speech-time count. Atomics: `swift-atomics`
(apple/swift-atomics, from 1.2.0, added to `project.yml` packages), `ManagedAtomic<UInt8>` for the two flags (effect on,
breathing on) and the reset request (2.4). All are read once per render, never per sample.

**Toggle ramp.** When either flag changes, the amounts (`a_comb`, `a_voc` and the pass-through gain, whose
effect-off value is 0) move linearly to their new values over 20 ms inside the units. Pitch A and the EQ bypass switch at once; they are only touched when the user
flips the switch.

### 2.4 Reset

The main thread increments an atomic reset generation; `CompanionStage` reads it at the top of each render and, when it
changed, zeroes its state (comb buffer, biquads, envelopes, RMS averages, `t`, phases) before processing the buffer and
the loudness stage flushes its look-ahead line on the same request (its level estimate stays, being a property of the voice).
The main thread never touches the buffers. Incremented by:

- `stopPlayback()` (barge-in, backgrounding), next to the time-pitch resets, so nothing of a stopped reply rings on;
- `SharedAudioEngine.beginReply()`, called by `VoicePipeline.processNextSegment` when it starts the first segment of a
  turn revision (`seg.index == 0`; a tool-pass resumption continues the same revision and does not call it; a
  `.restart` makes a new revision and so does), and by `VoiceController.preview` before its sample (through `TTSManager.sharedAudio`). Every reply thus
  starts at the same point of the breathing cycle. Speech that bypasses `processNextSegment` (the harness `speak_test`,
  `tts_speak`) does not reset; `t` stands still through silence, so it simply continues the cycle.

### 2.5 Level

**The user's requirement (2026-12-30): the speech is far too quiet at the phone's maximum volume; at least 12 dB more.** The
speaker route is already forced (`defaultToSpeaker`), so this is absolute level. Measured before (2026-12-30, the 12 s line,
default voice): speech level (power over the 10 ms frames at or above 0.02 RMS) -18.2 dBFS plain, -18.7 dBFS with the effect
(the effect's own chain loses 3.4 dB); peak -3.6 to -4.9 dBFS; crest factor 13 to 15 dB. +12 dB of speech level therefore
needs the peaks tamed by more than 8 dB, which a limiter alone cannot do (a look-ahead limiter at +12 dB gain reaches +9 dB of
speech level, the loss being the gain reduction it spreads around every peak). The stage that does it is `LoudnessStage` (`Volocal/Audio/LoudnessStage.swift`), applied to plain and effected voice
alike, mono 24 kHz, per sample:

1. **Gain.** The speech level (power average of the 10 ms blocks whose RMS is at least 0.02, the same speech-frame rule as the
   validation's analysis; 1 s averaging, `priorRMS` 0.12 for the first blocks) sets the gain that puts the speech at +1 dBFS
   RMS before the soft clip. A trim, moved by 3 % of the error per speech block (at most ±8 dB) against the level measured after
   the soft clip (30-block average), steers the speech that leaves the clip to -5.0 dBFS RMS (measured +12.8 to +13.4 dB over the synthesizer's level on the iPhone, with a post-chain level spread of 0.2 dB between plain and effected voices; -4.0 gave +13.6 to +14.0 and longer unpaired runs at chunk gaps), so voices and effects with a different
   crest factor end at the same level. Gain changes ramp linearly over the next 10 ms block; gain stays within -12 to +30 dB. The estimate counts a block only when it is speech throughout (block RMS at least 0.02 and each of its four 2.5 ms quarters at least 0.005), so blocks that are partly a gap between synthesized chunks never enter it and the gain does not depend on how fast synthesis runs. The render path is O(1) per sample (the limiter's window minimum is a monotonic queue and its average a running sum; no logarithm or generic call per sample). Measured on the iPhone in a Debug build while the phone reported thermal state Serious: the first version, with two 48-step loops per sample, took 7.8 ms per 512-frame call (37 % of audio time, offline timing of the same DSP); the stage in the live graph now takes 0.18 ms per 240-frame call (1.7 % of audio time, worst call 0.37 ms), and synthesis ran at 0.97 to 1.08 times real time with the stage on and 0.97 to 1.04 with it bypassed in the same session.
2. **Soft clip.** Untouched up to 0.40; above it `0.40 + 0.43·tanh((|x| − 0.40)/0.43)` (asymptote 0.83).
3. **Band limit.** A 2nd-order (Butterworth) low-pass at 9 kHz. The iOS mixer's 24 to 48 kHz conversion passes nothing above
   about 10 kHz (-4 dB at 10 kHz, -20 dB at 11 kHz, plain voice included), and the clipped peaks carry energy up to Nyquist: a
   sample sequence like +a, +a, -a, -a is a 6 kHz sine of amplitude 1.41·a. Measured at the mixer's output on the iPhone with a
   sample peak of 0.83 and no band limit: 1.07 (effect off) to 1.18 (effect on), over full scale. Offline on the captured chain,
   the band limit takes the converted peak from 1.31 to 0.92 for 0.2 dB of speech level.
4. **Look-ahead peak limiter.** 2 ms (48 samples) of look-ahead: the minimum over the last 48 sample ratios `0.9/|x|`
   (capped at 1), averaged over 48 samples, applied to the sample delayed by 47; instant attack, 30 ms release; a final hard
   clamp at ±0.9. It holds what the first three steps let through (the band limit's own overshoot of the clipped plateaus, a
   jump of the level estimate, a click in the source); ceiling 0.9 leaves the mixer's conversion room under full scale.

The harness reports the stage's counters with every `tts_capture` (`loudness`: speech blocks, limited and soft-clipped sample
counts, the largest limiter reduction, gain range, level estimate, peak, target and ceiling).

The reply's tail ends with the player's last frame and the stage's 2 ms look-ahead; `isSpeaking` and the echo window already
carry ~200 ms of stretcher latency.

### 2.6 Implementation notes

- `CompanionStage` and `LoudnessStage` are `AUAudioUnit` subclasses, effect type: `AUAudioUnit.registerSubclass(_:as:name:version:)`
  with `AudioComponentDescription(type: kAudioUnitType_Effect, subType: 'cmpv' / 'ldnl', manufacturer: 'Vlcl')`, one
  input and one output bus, mono 24 kHz (`ttsFormat`), channel capabilities 1 → 1. `registerSubclass` runs once (a static `let`) before the first init; they are created once with the
  synchronous `AVAudioUnitEffect(audioComponentDescription:)` when the engine first starts, retained, and reconnected
  in every `restartEngine` like the player. `allocateRenderResources` sizes every buffer to `maximumFramesToRender`;
  the render block allocates nothing, takes no lock, and does no I/O or timing calls. The DSP lives in plain structs
  (`CompanionDSP`, `LoudnessDSP`, `PhaseIntegrator`) working on `UnsafeMutablePointer<Float>`, unit-tested on the Simulator.
- Every site that handles the single `timePitch` today handles the EQ and the units too: creation in `start()`,
  `playbackRate`, `debugTimePitchRate`/`debugTimePitchPitch`, teardown, the reconnect in `restartEngine`, `stopPlayback`
  (the time-pitch `reset()` and the reset request).
- Live state: `SharedAudioEngine.companionEffect` and `.breathing` (like `playbackRate`), set from `SettingsStore.apply`
  at boot and on every change; they write the two flags.
- **Post-chain capture.** Inside the existing main-mixer tap closure (a second `installTap` would throw). The capture buffer
  is an `UnsafeMutablePointer<Float>` of 60 s at the tap rate, allocated once. One atomic 64-bit word holds the
  capture generation (high 16 bits) and the write index (low 48 bits); `captureOn` is an atomic flag. The tap reads
  the word at the start of a callback, writes channel 0 of the buffer, and publishes (same generation, new index) with
  a `compareExchange` against the word it read; if the exchange fails (a `startCapture` happened meanwhile) the
  callback's samples are dropped and nothing is published; at 60 s it stops appending. `startCapture` publishes
  (generation + 1, index 0) and then sets `captureOn`. `stopCapture` clears `captureOn`, reads the word with acquire
  ordering and, if its generation is the current one, copies that many samples, with no wait; otherwise it returns an
  empty capture. The tap runs at the mixer's output rate
  (48 kHz on the device, logged at install); `stopCapture` returns the copy converted to 24 kHz with
  `AVAudioConverter` (maximum quality, so the measurement adds no roll-off of its own), alongside the existing pre-effect capture and a **chain capture**: the loudness stage's input, taken inside the stage at 24 kHz with the same
  `PostChainCapture` (DEBUG builds), which is the effect chain's output at unity level, free of the loudness stage and of the mixer's conversion. The pre-effect capture starts at the first scheduled buffer and the post capture at
  `startCapture`, so the check aligns them by the cross-correlation of their 1 ms RMS envelopes.

### 2.7 Settings

`VoiceSettings` gains `companionEffect = true` and `breathing = true` (lenient decode, these defaults). The `set(key:)`
allowlist gains `voice.companionEffect` and `voice.breathing`; the Voice tab's two switches ("Companion effect", and
"Breathing" indented under it, disabled when the effect is off) and the harness (`set_voice` with the two keys) go
through that one path. Changes apply live.

### 2.8 Where it does not apply

Only the TTS player's chain. The mic path, echo cancellation, barge-in and the recogniser are untouched; the output
tap that feeds `EchoReturnEstimator` is on the main mixer, after the chain, so the echo estimate measures what is
played.

### 2.9 Performance

Offline on the Mac the full stage plus breathing processed 6 s of speech in under 0.1 s; the loudness stage adds about 100 operations per sample. On the phone the acceptance
criteria are the existing real-time ones: with the effect and breathing on, speaking while the LLM decodes, no underrun
and inter-segment gap p95 ≤ 150 ms.

## 3. Plan

One lane, `lane/voice`, three steps, reviewed before tests:

1. **Units + graph** (`Volocal/Audio/CompanionVoice.swift`: `CompanionDSP`, `BreathingClock`, `CompanionStage`;
   `Volocal/Audio/LoudnessStage.swift`: `LoudnessDSP`, `LoudnessStage`; `SharedAudioEngine.swift`: the chain, `beginReply()`,
   reset generation, live state, post-chain and chain capture; `project.yml`: swift-atomics; `VoicePipeline.processNextSegment`
   and `VoiceController.preview`: the `beginReply()` calls). Unit tests (sim-tagged, on the structs): comb impulse response at the stage output with
   `a_comb` 0.15 has a 5 ms echo of 0.15; vocoder of silence is silence; vocoder of a 220 Hz tone, after 2 s, is
   within 1 dB of the input RMS; breathing amounts stay within `[0, peak]`, the two phases differ, `t` does not
   advance through 1 s of silence after the 100 ms hangover; a generation bump makes a second run equal the first;
   output is identical (bit-exact) at buffer sizes 64, 256 and 512; the loudness stage lifts speech-like input by at least
   12 dB under the ceiling, brings a quiet and a loud voice to the same level, keeps silence silent, holds full-scale
   bursts under the ceiling, is bit-exact at buffer sizes 64, 256 and 512; `VoiceSettings()` decodes with both switches on.
2. **Settings + harness** (`SettingsStore.swift`, `VoiceSettingsView.swift`, `VoiceController.swift`,
   `HarnessCommandsCore.swift`): the two fields and allowlist keys, the two switches, `set_voice` accepting them,
   `voice.companionEffect` and `voice.breathing` in harness state, `tts_capture` returning the post-chain capture
   and the chain capture alongside the existing one, with the loudness stage's counters.
3. **Device check** `validation/vs01.sh` (serial-audio, covers `Volocal/Audio Volocal/Settings Volocal/TTS
   Volocal/Pipeline/VoicePipeline.swift`), speed set to 1.0, three `tts_capture llm:true` runs of the 12 s line the prototypes
   used ("Good morning. You slept about seven hours, ..." in `fx.swift`'s manifest; two full 0.25 Hz cycles) with the
   default voice: effect on + breathing on, effect on + breathing off, effect off.
   Thresholds come from the same analysis (`metrics.py`, `comb.py`, kept in `validation/vs01-analysis.py`) run on the
   prototype renders of that line (alba and marius, `20-hybrid-dry` and `33-breathing-deep`, measured 2026-12-29); the measured values are quoted so the margin is visible:
   Three captures per run: `pre` (the PCM handed to the player), `chain` (the loudness stage's input: the effect chain's output at
   unity level, 24 kHz) and `post` (the main mixer's output). The effect's criteria and the match use `chain`; the level criteria use `post`.
   - every run: 0 underruns, gap p95 ≤ 150 ms, every second of the pre-effect speech is found
     in the post-chain (at least 80 % of its 10 ms frames paired by the alignment, envelope correlation ≥ 0.5 over them;
     a loss under 200 ms inside one second is tolerated), no run of 50 ms or more of post-chain speech pairs with nothing
     (duplicated or stray audio of 50 ms or more; a duplicate under about 200 ms is partly paired by the warp and can slip
     through; chunk gaps leave runs of 10 to 30 ms, measured);
   - loudness (2.5), every run, plain and effected alike: the post-chain speech level is at least 12 dB above the pre-effect
     speech level over the matched frames whose pre RMS is above 0.02; the post-chain peak is under full scale and at least 0.8
     (the headroom is used); the stage's own peak never exceeds its ceiling; the three runs' post-chain speech levels
     (dBFS over the 10 ms frames at or above 0.02) lie within 1 dB of each other. The limiter's reduction and the soft clip's
     count are printed with the result;
   The alignment is a dynamic time warp of the 10 ms log envelopes (each referenced to its own upper quartile, flat
     penalty for an unpaired frame), because the player inserts silence into the post-chain only when synthesis runs
     slower than playback: long holds between segments and, on a hot phone, tens of short gaps between 80 ms chunks
     (2026-12-29: 127 gaps and holds of 0.7 to 1.1 s in one run), so no global lag fits. The per-frame metrics below use
     the paired frames only; the 40 to 90 Hz energy uses Hann-windowed contiguous paired runs of ≥ 200 ms;
   - effect on: cepstral peak at quefrency 110 samples (5 ms comb after +150 cents) ≥ 0.03 on the chain and
     ≤ 0.015 on the pre-chain (measured chain 0.078 to 0.083, pre 0.002 to 0.004); energy in 40 to 90 Hz down ≥ 6 dB
     (measured −14 to −15 dB); median voiced-frame pitch +100 to +200 cents (measured +149 to +150);
   - effect off: pitch within ±20 cents, 40 to 90 Hz within ±2 dB, cepstral peak at 110 ≤ 0.015;
   - breathing on vs off (same voice, same line): variance of the normalised 100 ms chain/pre envelope ratio, over
     frames whose pre-chain RMS is above 0.02, at least 1.5× larger with breathing on (measured 3.6×),
     and `voice.breathing` in state follows the switch;
   - **match with the approved prototype** (`validation/vs01-fx.swift`, the prototype renderer with only recipes `20-hybrid-dry`
     and `33-breathing-deep`; it is compiled and run by the check): each run's dry capture is rendered offline, and the phone's
     chain capture is compared with the render per band (100-300, 300-600, 600-1200, 1200-2400, 2400-4000, 4000-6000, 6000-9000,
     9000-12000 Hz; the level of each band against the same band of the dry capture, the mean over bands taken out because
     the render is peak-normalised): every band within 2 dB (measured at most 1.5 dB, 0.7 dB for the fixed recipe); the
     cepstral peak at 110 within 0.03 (measured at most 0.01 apart); the median pitch shift within 30 cents (measured at most 3 cents); the 40
     to 90 Hz energy against the speech level within 4 dB (measured up to 3.1 dB: the band holds the least energy, 15 dB below the speech); the envelope-ratio variance within a factor 2
     (measured 1.06). The comparison is made on the chain, before the mixer: the mixer's 24 to 48 kHz conversion is part of
     the iOS audio path, not of the voice.
   Evidence to `docs/ai/evidence/VS01/`.

Review before the tests (`scripts/review.sh pass`), tests once, iPhone check once, `scripts/lane.sh integrate`.
`docs/ai/initial-spec.md` section "Voice" gets the two settings and the signal path; the "Core focus" line is unchanged
(the effect is local DSP).

## 4. Not in this work

- Cloning a custom base voice (the Mimi encoder is available in FluidAudio; the user chose no base voice, so `alba`
  stays).
- Any per-mood change to the effect.
