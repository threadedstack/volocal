# The companion voice: spec and plan

Status: direction chosen by the user from audible prototypes (2026-12-28/29); plan reviewed (seven adversarial passes,
2026-12-29), awaiting the user's go. Build starts on the user's go. `docs/ai/initial-spec.md` is updated with these decisions when the work
merges.

## 1. What the user chose

Prototypes were rendered offline through the same PocketTTS CoreML engine and the same `AVAudioEngine` nodes the
iPhone uses (listening page: Volocal Voice Lab, rounds 1 and 2; prototype source `fx.swift`, recipes `20-hybrid-dry`
and `33-breathing-deep`). The user's choices:

- Base treatment: **"hybrid, no reverb"** (`20-hybrid-dry`): a short comb resonance (the "metal halo"), a quiet second
  voice a fifth higher (the "dual voice"), and a little channel vocoder. No reverb at all.
- Default behaviour: **"breathing deep"** (`33-breathing-deep`): the three effect amounts swell from zero to a peak on
  their own sine waves, each wave's speed itself drifting, so the effects arrive together and apart and the voice moves
  between almost natural and clearly synthetic. Without breathing, the fixed hybrid is the sound.
- No base-voice preference: `alba` stays the default voice. The effect applies to whichever voice is selected, so the
  other voices stay selectable as today.

The numbers in section 2 are the prototype's and are the authority; the words above only name them.

## 2. Spec

### 2.1 Signal path

Today: player → time-pitch (speed) → main mixer, mono 24 kHz (`ttsFormat`). New, two branches from the player:

```
player ─┬─ CompanionStage (AU) ─ time-pitch A (rate = speed, pitch = +150 c) ─ EQ ─┐
        │                                                                         ├─ main mixer
        └─ time-pitch B (rate = speed, pitch = +850 c) ─ delay D ─ DualGain (AU) ──┘
```

The player's output goes to both branches with `connect(_:to: [AVAudioConnectionPoint], fromBus: 0, format: ttsFormat)`.
Both time-pitch nodes carry the speed setting, so the branches stay the same length. The harmony branch reproduces the
prototype: Apple's time-pitch at +850 cents (the +150 lift plus a fifth) on the dry voice, 15 ms late, at its amount,
not coloured by the comb, vocoder or EQ.

**Delay D** (measured 2026-12-29 on the device: 16 ms, `docs/ai/evidence/VS01/branch-lags.json`) = 15 ms + (latency of branch A − latency of branch B), measured once in step 1 on the device with a
gated white-noise signal in **one run** at speed 1.0 with D set to 0, pitch A +150 and pitch B +850 (the working
pitches, so no pitch independence is assumed): the DEBUG harness command `voice_measure_branches` starts both
captures, then schedules two buffers on the player, each three 200 ms bursts with 200 ms gaps, separated by 1 s of
silence; the first plays with `a_dual` forced to 0 (branch A alone), and the first buffer's `.dataPlayedBack`
completion sets the stage's DEBUG-only mute flag (the stage, branch A, then writes zeros) and forces `a_dual` to 1, so
the second buffer plays through branch B alone (both buffers go through `scheduleTTSBuffer`, so the pre-effect
capture sees them; it gains a DEBUG-only optional `onPlayedBack` closure called from its existing `.dataPlayedBack`
handler, passed for the first buffer only). Both halves are in the same post-chain and pre-effect captures, so the
offset between the two capture starts is identical for both and cancels. Each branch's lag is the peak of the
cross-correlation between the 1 ms RMS envelope of its half of the post-chain capture and the 1 ms RMS envelope of the
same half of the pre-effect capture (resolution 1 ms). D = 15 ms + (lag of A − lag of B), written into the code as a
constant with the measured numbers in its comment, the same at every speed (both branches share one rate).
`AVAudioUnitDelay`, feedback 0, wet 100, low-pass cutoff 12 kHz (Nyquist at 24 kHz).

**EQ** (`AVAudioUnitEQ`, 3 bands, the prototype's `hybridGraph`):

| band | type | frequency | bandwidth | gain |
|---|---|---|---|---|
| 1 | highPass | 110 Hz | 0.7 | 0 |
| 2 | parametric | 4 kHz | 1.0 | +2.5 dB |
| 3 | highShelf | 9 kHz | 0.7 | +1.5 dB |

`globalGain` −2.5 dB (2.6).

With the effect off: pitch A = 0, every EQ band `bypass = true`, `globalGain` 0, `DualGain` outputs silence,
`CompanionStage` copies input to output. The branches stay connected; nothing is rebuilt on toggle.

### 2.2 `CompanionStage` (mono, 24 kHz)

Per sample, `x` the dry voice:

| Part | Definition | Fixed amount | Breathing peak |
|---|---|---|---|
| Comb | delay 5 ms (120 samples), feedback 0.15: wet = `buf[w]`; then `buf[w] = x + buf[w]·0.15`, `w` advances | 0.15 | 0.30 |
| Vocoder | 16 band-pass biquads (Q 6, constant-skirt form) log-spaced 150 Hz to 7.5 kHz on the voice and on a sawtooth carrier at 110 Hz (`2·(φ − ⌊φ + 0.5⌋)`); per band an envelope follower (attack 5 ms, release 30 ms) scales the carrier band; the sum is scaled by `min(rms_x / max(rms_sum, 1e-4), 16)` where both RMS values are per-sample one-pole averages of the squared signal with a 1 s time constant, both seeded with the first sample's square (the prototype's global level match is 5.6x on speech, so a cap of 4 would sit below the approved sound; 16 only guards the first moments after silence) | 0.12 | 0.30 |
| Pass-through | the dry voice above 4 kHz (`x` minus a 2nd-order Butterworth low-pass of `x` at 4 kHz) added at the **peak** vocoder amount (0.12 fixed, 0.30 breathing), constant in time, as in the prototype | | |
| Mix | `y = x·(1 − a_comb − a_voc) + comb·a_comb + voc·a_voc + passthrough` | | |

Every state update is per sample, so the output does not depend on the render buffer size.

### 2.3 `DualGain` (mono, 24 kHz)

Multiplies the harmony branch by `a_dual`: fixed 0.10, breathing peak 0.18, from the shared clock (2.4). Nothing else.

### 2.4 Breathing

Breathing on: `a_k(t) = peak_k · (0.5 + 0.5·sin φ_k(t))`, `φ_k(0) = φ_k0`, `dφ_k/dt = 2π · f_k · (1 + 0.7·sin(2π·g_k·t))`:

| k | f_k (Hz) | g_k (Hz) | φ_k0 (rad) |
|---|---|---|---|
| comb | 0.25 | 0.050 | 0 |
| vocoder | 0.18 | 0.035 | 2.1 |
| dual | 0.30 | 0.065 | 4.2 |

(the prototype's values: `driftHz` 0.05 × 1, 0.7 and 1.3). `t` is **speech time**, counted per sample: a sample at or
above 1e-4 in magnitude, or within 100 ms after one, advances `t` by one sample; other samples do not. A pause between
sentences therefore does not jump the effect. Breathing off: the fixed amounts (2.2, 2.3).

**Clock.** `CompanionClock` is one 64-bit atomic word: generation (high 16 bits) and speech-time frame count (low 48
bits), written only by `CompanionStage` at the end of each render, read by `DualGain` at the start of its render.
`DualGain` integrates `φ_dual` per sample from the count it last saw (`c0`) to the new one (`c1`, the same formula,
so both units agree): its sample `i` of a render of `n` frames uses count `c0 + min(i + 1, c1 − c0)`, so a span
shorter than the buffer (silence inside it) holds the amount for the rest of the buffer; after the render
`c0 += min(n, c1 − c0)`, so no count is skipped; `a_dual` is evaluated per sample from that count; on a new generation it restarts at `φ_dual0` and integrates
from count 0. The render order of the two branches is the engine's, so `DualGain` follows the stage's clock with a lag of up to
one render buffer; the bit-exact buffer-size test therefore covers `CompanionStage` only. Atomics: `swift-atomics` (apple/swift-atomics,
from 1.2.0, added to `project.yml` packages), `ManagedAtomic<UInt64>` for the word and `ManagedAtomic<UInt8>` for the
two flags (effect on, breathing on) and the reset request (2.5). All are read once per render, never per sample.

**Toggle ramp.** When either flag changes, the amounts (`a_comb`, `a_voc`, `a_dual` and the pass-through gain, whose
effect-off value is 0) move linearly to their new values over 20 ms inside the units. Pitch A and the EQ bypass switch at once; they are only touched when the user
flips the switch.

### 2.5 Reset

The main thread increments an atomic reset generation; `CompanionStage` reads it at the top of each render and, when it
changed, zeroes its state (comb buffer, biquads, envelopes, RMS averages, `t`, phases) before processing the buffer and
publishes the new generation in the clock word; `DualGain` resets when it sees the new generation in the word. The
main thread never touches the buffers. Incremented by:

- `stopPlayback()` (barge-in, backgrounding), next to the time-pitch resets, so nothing of a stopped reply rings on;
- `SharedAudioEngine.beginReply()`, called by `VoicePipeline.processNextSegment` when it starts the first segment of a
  turn revision (`seg.index == 0`; a tool-pass resumption continues the same revision and does not call it; a
  `.restart` makes a new revision and so does), and by `VoiceController.preview` before its sample (through `TTSManager.sharedAudio`). Every reply thus
  starts at the same point of the breathing cycle. Speech that bypasses `processNextSegment` (the harness `speak_test`,
  `tts_speak`) does not reset; `t` stands still through silence, so it simply continues the cycle.

### 2.6 Level and tail

The prototype normalised every render to the dry voice's peak, so the user heard the effect at the plain voice's loudness.
Without that the chain lost 6 dB on the iPhone (2026-12-29: −6.1 dB fixed, −5.7 dB breathing; the dry share is
`1 − a_comb − a_voc` = 0.73 at the fixed amounts, the harmony adds at most 0.18, and the EQ's `globalGain` −2.5 dB offsets
its +2.5 dB at 4 kHz and +1.5 dB above 9 kHz). A make-up gain of 2.0 (+6 dB, `CompanionVoice.makeupGain`) sits on both
branches: on A as the EQ's `globalGain` (−2.5 + 6.0 = +3.5 dB), on B as a factor on the dual amounts, so the harmony keeps
its share. Effect off is unity. The check asserts the post-chain level is within 1 dB of the pre-effect level with the
effect on (within 0.5 dB off) and that the post-chain capture never clips (peak < 0 dBFS).

The harmony's extra 15 ms means the reply's tail ends 15 ms after the player's last frame. Accepted: `isSpeaking` and
the echo window already carry ~200 ms of stretcher latency.

### 2.7 Implementation notes

- `CompanionStage` and `DualGain` are `AUAudioUnit` subclasses, effect type: `AUAudioUnit.registerSubclass(_:as:name:version:)`
  with `AudioComponentDescription(type: kAudioUnitType_Effect, subType: 'cmpv' / 'dulg', manufacturer: 'Vlcl')`, one
  input and one output bus, mono 24 kHz (`ttsFormat`), channel capabilities 1 → 1. `registerSubclass` runs once (a static `let`) before the first init; they are created once with the
  synchronous `AVAudioUnitEffect(audioComponentDescription:)` when the engine first starts, retained, and reconnected
  in every `restartEngine` like the player. `allocateRenderResources` sizes every buffer to `maximumFramesToRender`;
  the render block allocates nothing, takes no lock, and does no I/O or timing calls. The DSP lives in plain structs
  (`CompanionDSP`, `BreathingClock`) working on `UnsafeMutableBufferPointer<Float>`, unit-tested on the Simulator.
- Every site that handles the single `timePitch` today handles both nodes and the EQ: creation in `start()`,
  `playbackRate` (both rates), `debugTimePitchRate`/`debugTimePitchPitch` (node A), teardown, the reconnect in
  `restartEngine` (which today hard-codes `pitch = 0`), `stopPlayback` (both `reset()`s plus the delay's).
  Mono 24 kHz through `AVAudioUnitEQ`, `AVAudioUnitDelay` and the custom units is confirmed at engine start on the
  device at the beginning of step 1.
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
  `AVAudioConverter`, alongside the existing pre-effect capture. The pre-effect capture starts at the first scheduled buffer and the post capture at
  `startCapture`, so the check aligns them by the cross-correlation of their 1 ms RMS envelopes.

### 2.8 Settings

`VoiceSettings` gains `companionEffect = true` and `breathing = true` (lenient decode, these defaults). The `set(key:)`
allowlist gains `voice.companionEffect` and `voice.breathing`; the Voice tab's two switches ("Companion effect", and
"Breathing" indented under it, disabled when the effect is off) and the harness (`set_voice` with the two keys) go
through that one path. Changes apply live.

### 2.9 Where it does not apply

Only the TTS player's branches. The mic path, echo cancellation, barge-in and the recogniser are untouched; the output
tap that feeds `EchoReturnEstimator` is on the main mixer, after both branches, so the echo estimate measures what is
played.

### 2.10 Performance

Offline on the Mac the full stage plus breathing processed 6 s of speech in under 0.1 s. On the phone the acceptance
criteria are the existing real-time ones: with the effect and breathing on, speaking while the LLM decodes, no underrun
and inter-segment gap p95 ≤ 150 ms.

## 3. Plan

One lane, `lane/voice`, three steps, reviewed before tests:

1. **Units + graph** (`Volocal/Audio/CompanionVoice.swift`: `CompanionDSP`, `BreathingClock`, `CompanionClock`,
   `CompanionStage`, `DualGain`; `SharedAudioEngine.swift`: branches, `beginReply()`, reset generation, live state,
   post-chain capture; `project.yml`: swift-atomics; `VoicePipeline.processNextSegment` and `VoiceController.preview`:
   the `beginReply()` calls; `HarnessCommands.swift`: `voice_measure_branches` and the DEBUG mute/force atomics). First thing on the device: engine start with the new graph and the noise-burst measurement
   that fixes D (2.1). Unit tests (sim-tagged, on the structs): comb impulse response at the stage output with
   `a_comb` 0.15 has a 5 ms echo of 0.15; vocoder of silence is silence; vocoder of a 220 Hz tone, after 2 s, is
   within 1 dB of the input RMS; breathing amounts stay within `[0, peak]`, the three phases differ, `t` does not
   advance through 1 s of silence after the 100 ms hangover; a generation bump makes a second run equal the first;
   output is identical (bit-exact) at buffer sizes 64, 256 and 512; `DualGain` driven from the stage's clock word, with the per-sample count rule of 2.4,
   produces the same `a_dual` as the formula; `VoiceSettings()` decodes with both switches on.
2. **Settings + harness** (`SettingsStore.swift`, `VoiceSettingsView.swift`, `VoiceController.swift`,
   `HarnessCommandsCore.swift`): the two fields and allowlist keys, the two switches, `set_voice` accepting them,
   `voice.companionEffect` and `voice.breathing` in harness state, `tts_capture` returning the post-chain capture
   alongside the existing one.
3. **Device check** `validation/vs01.sh` (serial-audio, covers `Volocal/Audio Volocal/Settings Volocal/TTS
   Volocal/Pipeline/VoicePipeline.swift`), speed set to 1.0, three `tts_capture llm:true` runs of the 12 s line the prototypes
   used ("Good morning. You slept about seven hours, ..." in `fx.swift`'s manifest; two full 0.25 Hz cycles) with the
   default voice: effect on + breathing on, effect on + breathing off, effect off.
   Thresholds come from the same analysis (`metrics.py`, `comb.py`, kept in `validation/vs01-analysis.py`) run on the
   prototype renders of that line (alba and marius, `20-hybrid-dry` and `33-breathing-deep`, measured 2026-12-29); the measured values are quoted so the margin is visible:
   - every run: 0 underruns, gap p95 ≤ 150 ms, post-chain peak < 0 dBFS, every second of the pre-effect speech is found
     in the post-chain (at least 80 % of its 10 ms frames paired by the alignment, envelope correlation ≥ 0.5 over them;
     a loss under 200 ms inside one second is tolerated), no run of 50 ms or more of post-chain speech pairs with nothing
     (duplicated or stray audio of 50 ms or more; a duplicate under about 200 ms is partly paired by the warp and can slip
     through; chunk gaps leave runs of 10 to 30 ms, measured), and the post-chain level is within 1 dB
     of the pre-effect level with the effect on (0.5 dB off; 2.6).
     The alignment is a dynamic time warp of the 10 ms log envelopes (each referenced to its own upper quartile, flat
     penalty for an unpaired frame), because the player inserts silence into the post-chain only when synthesis runs
     slower than playback: long holds between segments and, on a hot phone, tens of short gaps between 80 ms chunks
     (2026-12-29: 127 gaps and holds of 0.7 to 1.1 s in one run), so no global lag fits. The per-frame metrics below use
     the paired frames only; the 40 to 90 Hz energy uses Hann-windowed contiguous paired runs of ≥ 200 ms;
   - effect on: cepstral peak at quefrency 110 samples (5 ms comb after +150 cents) ≥ 0.03 on the post-chain and
     ≤ 0.015 on the pre-chain (measured post 0.056 to 0.083, pre 0.004); energy in 40 to 90 Hz down ≥ 6 dB
     (measured −13 to −17 dB); median voiced-frame pitch +100 to +200 cents (measured +146 to +151);
   - effect off: pitch within ±20 cents, 40 to 90 Hz within ±2 dB, cepstral peak at 110 ≤ 0.015;
   - breathing on vs off (same voice, same line): variance of the normalised 100 ms post/pre envelope ratio, over
     frames whose pre-chain RMS is above 0.02, at least 1.5× larger with breathing on (measured 3.0× alba, 2.3× marius),
     and `voice.breathing` in state follows the switch.
   Evidence to `docs/ai/evidence/VS01/`.

Review before the tests (`scripts/review.sh pass`), tests once, iPhone check once, `scripts/lane.sh integrate`.
`docs/ai/initial-spec.md` section "Voice" gets the two settings and the signal path; the "Core focus" line is unchanged
(the effect is local DSP).

## 4. Not in this work

- Cloning a custom base voice (the Mimi encoder is available in FluidAudio; the user chose no base voice, so `alba`
  stays).
- Any per-mood change to the effect.
