# Conversation feel — plan (user request 2026-12-30)

The user, after talking to the app with the companion voice merged (main fccd59cca):
1. "The volume is still too low. It needs at least 12 dB more." The voices "don't sound like they did when testing" (the prototype renders the user approved, scratchpad `fx/fx.swift` recipes 20-hybrid-dry / 33-breathing-deep, see `companion-voice-plan.md`).
2. "The model should be friendly, but NOT in a romantic way. The relationship should be strictly platonic."
3. "There is no face animation for when the AI is thinking, so I don't know if it heard me." It should show thinking on the face, not always the same, changing with the context of the conversation.
4. Long waits when the model takes longer: fill the gap so it does not feel as long (the user is open to options; the choice below is Claude's).
5. The conversation feels disjointed; make it feel like talking to another thing.

Facts checked in the code before planning: the audio session already forces the loudspeaker (`SharedAudioEngine.sessionOptions` = defaultToSpeaker), so item 1 is absolute level, not routing. The pipeline already streams sentence by sentence to TTS and supports barge-in (`VoicePipeline`), and the face already has a `thinking` phase lane (`PipelinePhase`), which the user cannot see as thinking: the phase is not distinct enough and never varies.

## Lanes (independent, one sub-agent each, each with its own iPhone check)

### L1 `voice-loud` — loudness and prototype match
- Replace the flat make-up gain by a loudness target for synthesized speech: measure the integrated level of each TTS chunk stream (short-term RMS of speech frames, the same speech-frame rule `vs01-analysis.py` uses) and drive the output gain so speech sits at a fixed target with a peak limiter before the mixer, so the +12 dB the user asks for never clips. The target is chosen so the output peaks just under full scale at the phone's maximum volume (measured in the vs01 capture: post peak between 0.8 and 1.0 on the loudest sentence of the run). Plain voice (effect off) gets the same target, so switching the effect does not change loudness.
- Prototype match: render the vs01 sentence offline with the approved recipe (fx.swift, 20-hybrid-dry + 33 breathing), capture the phone's post-chain output for the same sentence (tts_capture), compare by spectrum per band (ceps 110 Hz comb depth, pitch shift in cents, the low band, the vocoder bands) and by level; fix every divergence in the realtime chain (sample-rate assumptions, gain caps, breathing amount) until the phone's capture is within the vs01 tolerances of the offline render. Add the comparison to vs01 as a criterion.
- The dual voice (the pitched-up second voice, branch B of the companion graph) is removed completely: the user does not like it ("sounds pitched up and slightly out of tune"). The loudness target and the offline-render match apply to the single remaining branch (+150 cents, comb, vocoder, breathing, EQ).
- Check: vs01 extended (level target, limiter engaged without clipping, offline-render match). au02 (echo) re-runs since output level changes.

### L2 `persona-platonic` — strictly platonic default persona
- Change the default persona text (the user-editable persona, not the frozen prompt format, mood-tag instruction or tool wording) so the relationship is friendly and strictly platonic; remove anything that invites romance or endearments; add the rule in the persona's own words. Reset-to-default picks up the new text; existing saved custom personas are untouched.
- Check: a sim-tagged unit test that the default persona contains the platonic rule and no endearment vocabulary; one on-device spoken turn with an affectionate user line, where the reply has no romantic content (assert on the absence of a small list of romantic/endearment words in the reply, taken from the persona rule itself, not model-specific wording).
- Note for the user: if v4 was trained with the previous persona text, the training side needs the new text; nothing is posted on issue #1 until the user says so.

### L3 `face-thinking` — visible, context-driven thinking
- The thinking phase becomes a visible expression family, not one static state: pondering (eyes up-left drift, brow raise), curious (head tilt, wide eyes), amused recall (half smile, eyes narrow), concerned (brow knit), focused (lids lower, eyes centre). Each has its own motion loop (eye drift path, blink rhythm, brow/mouth micro-motion) rendered in the existing Canvas without per-frame allocations.
- The expression is chosen locally the instant the utterance ends (no model call): from the final transcript's form (question, request, statement, correction, story), the current mood of the conversation (last mood tag), and the previously shown thinking expression, which is excluded so it never repeats twice in a row. Intensity grows with the wait.
- The listen→think transition also gives an immediate acknowledgement: a nod or a blink at utterance end.
- Check: sim-tagged tests for the chooser (form + mood → expression, no repeat) and the face parameters per expression; a device run that drives three turns and reads the face state through the harness (phase thinking, expression differs across turns, nod fired at utterance end).

### L4 `turn-flow` — fill the gap, measure the turn
- Backchannels: a small set of short spoken acknowledgements ("Mm-hm.", "Let me think.", "Good question.", "One moment.") pre-rendered once through the current voice (effect applies) and cached on disk per voice/effect setting; one is spoken right after the acknowledgement nod only when the predicted first-token wait (running median of recent turns' measured first-token latency) is longer than the backchannel's duration; chosen by the same transcript form as L3 (a question gets "Good question." or "Let me think.", a request gets "One moment." or "Mm-hm."), never the same twice in a row. Barge-in cancels it like any speech. No fixed delays.
- Prefill on the partial transcript: when the STT partial has settled for a word boundary, start the model's prompt processing on the partial so that the final transcript needs only the delta (the frozen prompt wording is not touched; this is when the prefill runs, not what is in it).
- Per-turn latency breakdown logged and exposed through the harness: utterance end → final transcript, → prefill done, → first token, → first audio, → speech start. The device check prints it for three turns.
- Check: unit tests (predictor, chooser, cache keying); device run of three turns: backchannel spoken only when predicted wait > its duration, no clipping of the backchannel by the reply (ordered queue), latency breakdown present, prefill overlap measured (first token after final transcript is shorter than with prefill off, same phone, consecutive turns).

## Rules that apply
Review before tests (`scripts/review.sh pass`), run only named checks, never loosen a check, fix in app code, frozen prompt/tool wording, no fixed waits, evidence under `docs/ai/evidence/<CHECK>/`, lane integrate only with an empty `build/failed-checks`.
