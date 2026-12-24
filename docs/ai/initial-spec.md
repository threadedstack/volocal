# Project Spec: Volocal Fork — On-Device Voice Companion with Expressive Robot Face

> Revision 3.4 (2026-12-23, adds the saved conversation and memory, section 4J; details in `docs/ai/context-plan.md`). Revision 3.3 (2026-12-22, adds camera and vision, section 4H). Revision 3.2 (2026-12-19, plan review rounds 1-3) superseded revision 2. Fork: `threadedstack/volocal` (from `fikrikarim/volocal`).

## 1. Objective
Turn Volocal (Swift, SwiftUI, XcodeGen, iOS 17+) into an offline-first conversational AI companion with an expressive robot face, running **all AI on the iPhone**.

1. **Run everything on the phone (the main goal).** Speech-to-text (STT), the LLM and text-to-speech (TTS) all run on the iPhone by default. Keep Volocal's real-time voice loop: `SharedAudioEngine` → `Parakeet EOU` STT → LLM → `MoodTagParser` → `SentenceBuffer` → `PocketTTS`, with barge-in and hardware echo cancellation.
2. **The expressive face is the core feature.** Build a native SwiftUI `Canvas` robot face with a **wide range of moods and expressions**. It blends smoothly between them and reacts in real time to pipeline state, audio level and mood tags from the LLM.
3. **Users can customize the brain.**
   - Pick or download the on-device LLM.
   - Write and save personas (system prompts).
   - Optionally use a remote OpenAI-compatible server over **Tailscale**. This is secondary and always falls back to the phone.
4. **The AI can see and use tools (rev 3.3, required).** It takes a camera image when the user asks it to look, or a frame every N ms in continuous mode, and the images are part of the conversation (section 4H). Looking is the first tool of a general tool-calling layer (section 4I) that later tools such as web search and code execution plug into.
5. **Borrow from PocketPal AI.** Rewrite the relevant features of `a-ghorbani/pocketpal-ai` (cloned at `../pocketpal-ai`, React Native/TypeScript) in native Swift: model catalog and Hugging Face downloads, chat templates, model settings, persona profiles ("pals") and remote-server support.

## 2. Constraints & Target Hardware
* **Target device:** iPhone 13 Pro Max (A15 Bionic, **6 GB RAM**, iPhone14,3). It is connected and paired for development. A physical device is required because the Neural Engine isn't available in the Simulator. Budget model memory so STT, LLM and TTS can all stay loaded at once.
* **Toolchain:** iOS 17+, Xcode 16+, XcodeGen (installed), fastlane via Bundler.
* **No `WKWebView`:** Don't embed JavaScript or HTML face libraries. The face is pure SwiftUI `Canvas` / `TimelineView` with no heap growth and bounded transient allocation per frame (allocs/frame within a small measured budget over an empty-Canvas baseline), so it doesn't compete with the LLM's memory. The face view depends only on `FaceController` and `AudioLevels`, never on per-token published text.
* **Memory (rev 3):** the app carries the `com.apple.developer.kernel.increased-memory-limit` entitlement; the usable ceiling is measured as `phys_footprint + os_proc_available_memory()` on the entitled build (measured on iPhone 13 Pro Max: 3072 MB un-entitled, 4096 MB entitled; `extended-virtual-addressing` not needed), models that would exceed 85% of it are `wontFit` with no override, and a load-in-progress sentinel guards against crash loops. `n_ubatch` is a memory parameter (128 for vocabularies over 150k tokens) because the logit buffer was expected to dominate hybrid-model overhead (A05 measured only ~30 MB growth at 512 vs 128 on Metal, so 128 is chosen mainly for prefill speed and chunk latency; reply cap counts only post-think tokens with a separate think budget); quantized KV is used only with flash attention enabled and only where it saves meaningfully. **Context size (rev 3.5):** the context of a local model is decided once, when it loads, and stays that size until the user changes it. A size the user chose is marked on disk before the model loads with it and unmarked once the model has answered; a marker found at launch means the previous launch died with that size, so the size goes back to automatic and the user is told. It is the user's value for that model when set (Settings > Brain > Context size, any value up to the model's trained `<arch>.context_length`, stored per model, with a warning when it is past what fits and "Reset to automatic"), otherwise the automatic size: `min(trained length, what fits)`, where what fits is `0.60 x memory ceiling` minus everything else resident (app, speech models, the vision projector and encoder buffer), minus the weights and fixed costs, divided by the KV bytes per token (`attention layers x KV heads x (key length x K type bytes + value length x V type bytes)`, from the GGUF; Qwen3.5's 6 attention layers make a long context cheap), in steps of 256. The memory gate judges a model at its automatic size; a larger size the user chose is warned about and allowed. A barge-in cancels the LLM and TTS but must not reset the speech recognizer mid-utterance, so the user's interrupting words are kept. Recurrent/hybrid models restore a saved system-prompt state each turn instead of re-prefilling. Rev 3.2: the mood instruction lists ALL moods for every model (small models included); the saved prefix state is rolling per turn with a bounded voice-mode history; TTS must stay real-time (no underrun, inter-segment gap p95 <= 150 ms) while the LLM decodes on the GPU; a mid-stream remote stall is detected on token inter-arrival (about 1.5 s) and the local continuation is prefilled while queued audio plays; echo-sourced end-of-utterance text must never start a turn; a model is marked bad only after repeated load-crash evidence, never the default.
* **Offline by default:** The app must boot and hold full conversations in Airplane Mode: no cloud keys and no required network calls. Network is used only for optional model downloads and the optional remote LLM.
* **App Transport Security:** `project.yml` (the source of the generated `Info.plist`) sets `NSAppTransportSecurity` / `NSAllowsArbitraryLoads: true`, plus `NSLocalNetworkUsageDescription`. The remote endpoint is user-configurable and may be plain `http` to a tailnet IP or name that cannot be enumerated; tailnet traffic is WireGuard-encrypted.
* **NetworkGate (X01):** every app-initiated network use (model, catalog and voice downloads, remote LLM calls) first calls `NetworkGate.allow(.download | .remote)`. It is backed by a passive `NWPathMonitor` and refuses with a clear error when the device has no usable path, or when `.remote` is requested in `localOnly` mode; an unknown path is allowed. The boot path never calls it, so the app boots and converses with the models on disk and no network. In DEBUG, `-VolocalOffline 1` (or the `set_network offline` command) is the offline switch: the gate then refuses every call and records it as a blocked attempt. The drawer shows the path state.

## 3. Repository Additions & Modifications
Based on the existing `Volocal/` structure:

* `App/`: existing entry point and model loading. Add the new Settings screens (see section 4F).
* `Audio/`: existing `SharedAudioEngine`. Add a lightweight RMS level publisher.
* `STT/`: existing Parakeet EOU via FluidAudio. Stays on the phone.
* `LLM/`:
  * `LLMBackend.swift` (NEW): protocol, config and fallback coordinator.
  * `LocalLlamaProvider.swift` (REFACTOR): wraps the existing `LlamaContext` / `LLMManager`. Swappable models, chat templates and sampling settings.
  * `RemoteOpenAIProvider.swift` (NEW): streaming client (Server-Sent Events) for OpenAI-compatible servers reached over Tailscale.
  * `ChatTemplates.swift` (NEW, from PocketPal): picks a template from GGUF metadata or a preset (ChatML, Llama 3, Gemma, Phi, Qwen, Mistral …).
    * Decision (A04): presets are hard-coded; thinking is a per-model `ThinkingPolicy` (Qwen empty `<think>\n\n</think>\n\n` prefill when off). Output always passes a stop-string matcher and a streaming `ThinkFilter`, so reasoning never reaches TTS, the face or history. Control-token strings in persona/user/assistant text are neutralised before rendering; BOS is never doubled.
* `Models/`:
  * `ModelRegistry.swift` / `UnifiedModelManager.swift` (EXTEND, from PocketPal): a list of recommended GGUF models sized for 6 GB, Hugging Face search and download with progress, resume and delete, importing a local GGUF, and an active-model setting.
  * Decision (D03): downloads run one at a time with a free-space preflight and a mandatory sha256 (a file without one is refused). Data goes to a `.part` file with an ETag meta file. Resume (after pause, app background, kill or a transient error) sends `Range: bytes=<part>-` plus `If-Range` with the stored ETag: 206 appends, 200 truncates and restarts from zero; 416 or a bad `Content-Range` removes the part and restarts (at most 2 times); an expired link is refreshed and resumed (at most 3 times). The sha256 covers the whole file (the existing part is hashed first), the file is verified and then moved atomically. Unfinished downloads are re-queued at launch.
* `Persona/` (NEW, from PocketPal "pals"):
  * `Persona.swift`: model with name, system prompt, optional default model and sampling overrides.
  * `PersonaStore.swift`: saved and persisted personas (CRUD), active persona, reset to the built-in default.
* `TTS/`: existing PocketTTS via FluidAudio. Stays on the phone. Voice choice and rate are configurable. On iOS 18+ the stateful FlowLM (`flowlm_stateful.mlmodelc`, same weights, 8 decode steps, the key/value cache kept inside the model as CoreML state) is used: it is downloaded with the TTS models (and in the background on an install that only has the legacy model, never on cellular), and the legacy FlowLM remains the fallback. The LLM and the synthesiser take turns (`SpeechPriority.llmShouldYield`): the LLM decodes while synthesis has nothing to do or at least 6 s of audio is queued, otherwise it waits, and with every layer on the GPU it runs one CPU thread while speech is active. Long replies play without pauses between sentences at full quality. Speech starts as soon as the first sentence is synthesized; nothing holds it back.
* `Pipeline/`:
  * `VoicePipeline.swift` (MODIFY): emits pipeline state and runs `MoodTagParser` before `SentenceBuffer`. Also parses inline mood changes in the middle of a reply.
  * `SentenceBuffer.swift`: existing sentence splitter (splits on `.!?:;`, max 200 chars).
  * `MoodTagParser.swift` (NEW): removes `[mood:xxx]` / `[mood:xxx:intensity]` tags from the token stream.
* `Vision/` (NEW, rev 3.3): `CameraService.swift` (capture, newest-frame buffer), `VisionContext.swift` (mtmd projector, encoding, cached frame embeddings), `FrameWindow.swift` (per-turn frame selection), `ImageEncoding.swift` (downscale, RGB bitmap, JPEG for the remote LLM).
* `Face/`:
  * `Mood.swift` (NEW): the full mood list and each mood's expression parameters.
  * `FaceState.swift` (NEW): `PipelinePhase`, `ExpressionParams` and blending math.
  * `FaceController.swift` (NEW): blink scheduler, quick eye darts (saccades), gaze drift, audio-level smoothing and expression transitions.
  * `RobotFaceView.swift` (NEW): full-screen SwiftUI `Canvas` renderer with a subtle controls overlay.

## 4. Component Specifications

### A. `LLMBackend` Protocol & Routing (phone first)

```swift
enum LLMMode: String, Codable, CaseIterable {
    case localOnly                         // DEFAULT
    case remotePreferredWithLocalFallback
    case remoteOnly
}

struct RemoteServerConfig: Codable {
    var baseURL: String = "http://100.119.72.125:8080/v1"   // Mac on the tailnet; user-editable
    var modelName: String = "local"                         // user-editable; can list /v1/models
    var apiKey: String = ""
    var timeoutSeconds: TimeInterval = 2.5
}

struct LLMConfig: Codable {
    var mode: LLMMode = .localOnly
    var localModelID: String                 // user-selected GGUF
    var sampling: SamplingParams             // temperature, top_p, top_k, min_p, repeat penalty, max tokens, context size
    var remote: RemoteServerConfig = .init()
}

/// rev 3: typed events so the router can restart/continue a turn and the pipeline can reset downstream parser state.
enum LLMEvent { case token(String); case reset(ResetReason); case routeChanged(to: String); case reasoning }
enum ResetReason { case restart, continue }   // rev 3.1: restart clears everything; continue keeps queued text/SentenceBuffer and resets only ThinkFilter + MoodTagParser. `.reasoning` is a signal only: never spoken, parsed or stored in history.

protocol LLMBackend: AnyObject {
    var isReady: Bool { get }
    func streamResponse(messages: [ChatMessage], params: SamplingParams) -> AsyncThrowingStream<LLMEvent, Error>
    func cancel()
}
```

* **Settings persistence (A06):** `SettingsStore` keeps all settings in `Application Support/settings.json` (schema-versioned, atomic, saved on every change); the remote API key lives only in the Keychain. Sampling and context parameters are stored per model id; a `loadingModelSentinel` backs the crash-loop guard.
* **On-device is the default and the main path.** `LocalLlamaProvider` runs the GGUF model the user picked, on the GPU via Metal. A default small model ships in the recommended list, and the app must work fully without any remote setup.
* **Local provider internals (A07):** `LLMManager` is a thin coordinator that owns `LocalLlamaProvider` and exposes the single `LLMBackend` the pipeline streams from (R02 swaps in the router). `messages` is the conversation ending with the user turn; a leading `.system` message overrides the persona for that call. History sent to the model is bounded to the last 6 turns or ~600 tokens (whichever is smaller; user-configurable), dropped in whole turns with 2 turns of hysteresis so the token prefix stays stable between cuts. **Prefix reuse:** non-recurrent models (Gemma, Llama) keep the live KV prefix and `llama_memory_seq_rm` the divergent tail (`[llm.prefix] mode=seq_rm`); recurrent/hybrid models (qwen35, LFM2.5) cannot roll back, so `LlamaContext` snapshots `llama_state_seq_get_data` while prefilling, at two boundaries (end of the persona + mood instruction = system checkpoint, start of the last user turn = rolling clean-history checkpoint) and restores the longest snapshot whose token-prefix hash matches (`mode=checkpoint`); anything else is a full prefill (`mode=full`). Reuse never changes output (temp-0 parity on qwen35, gemma3, llama, lfm2). Aborted turns leave the KV dirty (`prefixValid=false`); the snapshots are independent copies, so the next turn restores them. Model swap: unload, 100 ms settle, load; never two chat models resident (the search embedding model and, with C02, a side context on the same weights are counted in the fit check instead); last request wins.
* **Customizable thinking LLM.** Users choose the active on-device model from downloaded or imported GGUFs, and can tune sampling settings for each model or persona (PocketPal-style). For remote, users edit the endpoint and model name, and can fetch available models from `GET {baseURL}/models`.
* **Remote server (optional, configurable).** Reached over **Tailscale**, not a `192.168.x.x` LAN. The default base URL is the Mac's tailnet IP `100.119.72.125` (MagicDNS `lances-macbook-pro`), and the user can fully edit it (host, port, path, key, model, timeout). Settings include a "Test connection" button.
* **Audio/pipeline robustness (A02a):** a pure `TurnTracker` decides turn completion (generation ended and no pending sentence), every playback completion is epoch-stamped, `stopPlayback()` never calls `play()`, engine restarts are serialized/debounced/idempotent and recover from interruptions, device route changes and configuration changes (pipeline phase `.interrupted` until the engine is back), the speech recognizer is reset by its own processing task right after each end-of-utterance, and barge-in by partial text is disabled while hardware echo cancellation (`aecActive`) is not active.
* **Spoken interruption (A02b):** the barge-in gate compares the mic level with the echo the mic actually receives. `EchoReturnEstimator` keeps the median of (mic level − output level) over the last 120 level buckets in which the assistant was speaking and nobody else was (reset at every engine restart); the gate threshold is that measured echo plus the configured margin (0.15), and the plain output-peak threshold applies until 20 samples exist. With echo cancellation removing the assistant's voice, a voice at normal level interrupts even while the assistant speaks without gaps. Words the recogniser had already decoded before the interrupting voice began (`echoPrefix`) are not part of the word criterion or of the next user turn. Both sides of the echo measurement are peak-held over the same 350 ms, so a mic bucket that falls into a gap between syllables does not under-read the echo. A voice is noticed from the mic level about 100 ms after it starts (`NearEndDetector`): the playback is ducked to 0.1 within 30 ms so the voice processing and the recogniser hear the speaker cleanly, and it comes back when the voice ends unconfirmed (1.2 s) or after 2.5 s without confirmation (the echo return is then measured again). A voice that stays clearly above the gate for 450 ms stops the reply on level alone, without waiting for the recogniser's words; otherwise the three-word criterion confirms it. Stopping playback also flushes the time-stretch unit, so nothing of the reply is heard after the interruption.
* **`RemoteOpenAIProvider`:** uses native `URLSession.bytes(for:)` to read Server-Sent Events (`POST {baseURL}/chat/completions`, `stream: true`). Cancels cleanly on barge-in.
* **Fallback coordinator:** in `remotePreferredWithLocalFallback` mode, if connecting or the first token takes longer than `timeoutSeconds`, cancel the HTTP request immediately, show a subtle status indicator (always visible on the face, not only in the drawer) and retry the turn on `LocalLlamaProvider`. The budget is time to the first non-empty content delta (reasoning deltas use a longer budget); any pre-first-content failure including HTTP 4xx falls back; a stream that ends without `[DONE]`/`finish_reason` is a midstream failure; mid-turn failure continues locally from all emitted text via an open assistant turn, kept out of history. The on-device model stays loaded so fallback is instant. (R02) Circuit breaker: two consecutive counted failures skip the remote for 30 s; a connect-phase failure on a cold path, a first-content timeout within 5 s of a user cancel, and a barge-in cancel are not counted; the first STT partial pre-warms the path with `GET /models`; the pipeline (not the router) decides restart vs continue by whether a segment began playing, and supplies the clean-text prefix cut at the last complete word.

### B. Personas (customizable system prompt)
* Users can create, edit, duplicate, delete and select personas in Settings. Each persona has a name, a prompt and optional model and sampling overrides. Personas are persisted locally.
* A built-in **Default Persona** that can be reset:
  > You are a friendly, natural conversational companion running on a desk device. Keep replies short (1 to 3 concise sentences). Never use markdown, bullet points, asterisks, or emojis because your words are spoken aloud.
* **Mood instruction placement (M01):** `PromptComposer` builds persona text (stripped of mood markers) plus a composer-owned instruction that is always last and passed as the provider's protected suffix; the instruction groups all 33 moods compactly (about 184 tokens on Qwen3.5, budget 250). `Mood.resolve` is exact, alias, unique prefix, Levenshtein <= 2, else neutral; `Mood.resolveExact` (no fuzzy) is for bare `[word]` tags.
* **Mood instruction is always appended.** The app appends a mood-tag instruction to every persona's prompt, generated from the `Mood` enum, so the face keeps working whatever the user writes:
  > Start every reply with exactly one mood tag like `[mood:happy]`, chosen from: {all moods}. You may optionally add an intensity 1–3 (`[mood:happy:3]`) and may insert a new mood tag mid-reply when your feeling changes.

### C. `MoodTagParser`
Sits between the `LLMBackend` token stream and `SentenceBuffer`, so mood tags never reach `PocketTTS`:
1. Buffer the start of each assistant turn only while the text is whitespace or a prefix of `[mood`, up to ~32 characters or until `]`; release immediately on the first non-matching character. The local backend prefills the assistant turn with `[mood:` to force the tag.
2. Match `^\s*\[mood:([a-z_]+)(?::([1-3]))?\]\s*`. Accept synonyms and aliases (for example `cheerful`→`happy`, `mad`→`angry`); unknown words map to the closest mood or `.neutral`.
3. If it matches, send the `Mood` and intensity to `FaceController` and remove the tag before passing the rest to `SentenceBuffer`.
4. If no valid tag appears within the buffer limit, flush the text unchanged with `.neutral`, so speech isn't delayed.
5. Watch for `[mood:…]` tags in the middle of the stream too: remove them and trigger expression changes timed to where they fall in the spoken text. Mood events share an ordered queue with spoken segments and fire when the segment's audio begins playing; a trailing tag fires after the preceding segment finishes.
6. Malformed tag variants (`[happy]`, `**[mood: x]**`, `[mood:very happy]`) are swallowed (resolved to the closest mood or neutral) and never spoken; history keeps the tagged raw form for the LLM and the clean form for the UI.
   - Whitespace around a removed mid-stream tag collapses to one separator kept only when text continues on both sides, so joined chunks never fuse words. Bare `[word]` consumes only canonical names and non-ordinary-word aliases. `TTSText.normalize` removes mood tags and partial tags; other bracketed text keeps its words and loses only the bracket characters.

### D. Audio Level Tap (`SharedAudioEngine`)
**Decision (AU01, measured on iPhone 13 Pro Max):** with voice processing on, `installTap` on the input node (even behind a mixer) is delivered in 100 ms blocks (4800 frames at 48 kHz) regardless of `bufferSize`, so the mic is read through an `AVAudioSinkNode` (one callback per 10 ms render quantum, `audio.preferredIOBufferMs` = 10 honoured). `AudioLevels` publishes a per-callback RMS (`vDSP_rmsqv`, -60...-10 dB mapped to 0...1) via try-lock writes; a callback larger than ~20 ms is split into ~20 ms sub-blocks stamped from `AVAudioTime.sampleTime`. STT receives ~85 ms chunks assembled in a format-keyed pool of 12 buffers with a free-list (`PooledAudio` returns its slot in `deinit`, so `.bufferingNewest(8)` can never alias a buffer); an empty pool drops the newest buffer and counts it (`drops`).
A lock-free or throttled (~30 Hz) RMS level (`Float`, normalized to `0.0...1.0`) taken from:
* the **mic input** while `phase == .listening`, which drives listening attention and eye dilation;
* the **playback output** while `phase == .speaking`, which drives the mouth/visor and eye bounce in sync with speech.

### E. `Face/` Module — CORE FEATURE (native SwiftUI `Canvas`)
* **Pipeline phases (`PipelinePhase`):**
  * `.idle`: slow breathing scale, occasional random quick eye darts, a natural blink every 3.5–6.5 s, and drowsiness (eventually `.sleepy`) after long inactivity.
  * `.listening`: slightly wider eyes, attentive centered gaze, slight scaling with mic level.
  * `.thinking`: gaze drifts up or to the side with a soft rhythmic shimmer.
  * `.speaking`: centered gaze, mouth and eye movement driven by TTS output level.
  * `.interrupted`: quick blink, then back to `.listening` (triggered by Volocal's barge-in guard).
* **Moods (`Mood`), a wide range.** At least:
  * neutral, happy, joyful/excited, warm, love
  * curious, thinking, confused, skeptical
  * surprised, amazed, scared/anxious
  * sad, disappointed, lonely
  * angry, annoyed/frustrated, determined
  * embarrassed/shy, proud/smug, mischievous/playful
  * sleepy/tired, bored, relieved, silly
  * listening-attentive

  The `Mood` enum has 33 cases: neutral, happy, joyful, excited, warm, love, curious, thinking, confused, skeptical, surprised, amazed, scared, anxious, sad, disappointed, lonely, angry, annoyed, frustrated, determined, embarrassed, shy, proud, smug, mischievous, playful, sleepy, tired, bored, relieved, silly, attentive. Each mood has a parametric `ExpressionParams` definition. Pipeline phase is layered on top of mood, and mood can go up or down with intensity 1–3.
* **Expression parameters** (per eye where useful): eye width and height, roundness/corner radius, upper and lower lid curve, lid angle (tilt), brow position and angle, pupil/iris size, gaze offset, how fast and how often to blink, squash/stretch, wobble/tremble, glow strength, color tint, and a mouth or visor line (curve, openness, width). Optional extras per mood: tears, blush, sparkles/hearts, sweat drop, "Zzz", question mark, anger mark.
* **Transitions:** blend smoothly between `ExpressionParams` with spring or ease-out curves (about 150–400 ms, varying by mood). Moods are layered as base mood, then pipeline phase, then short reactions (blink, double-take, wince). Reaction triggers: a mood change to surprised/amazed/scared fires a double-take, a barge-in fires a wince, a consumed end-of-utterance fires a small nod; blinks are periodic and on interruption. Idle micro-movements continue during every mood.
* **Renderer (`RobotFaceView`):**
  * Pure black `#000000` background (saves power on the OLED screen and blends with the bezel).
  * High-contrast glowing shapes in a configurable accent color (default cyan/white), drawn inside `TimelineView(.animation)`.
  * Tap anywhere to toggle a minimal drawer overlay, so the default view is just the face.
  * A mood preview/test gallery in Settings to try every expression and intensity.
  * Keep the screen awake (`UIApplication.shared.isIdleTimerDisabled = true`) while the face is showing.
  * **Orientation:** the app runs in portrait and in both landscape orientations. The face keeps its proportions and is fitted and centred in whatever space it has (limited by height in landscape, black on either side). In landscape the drawer is a panel on the trailing side and the transcript a column on the leading side, so neither covers the eyes or the mouth. A setting locks the whole app to Auto (follow the device), Portrait or Landscape.

### F. Settings (drawer overlay)
* **Brain:** LLM mode (default on-device), active on-device model, model manager (download, import, delete, show storage and RAM use), sampling settings, chat template.
* **Persona:** list, edit, select, reset to default.
* **Remote (optional):** Tailscale base URL (default `http://100.119.72.125:8080/v1`), model name and list, API key, timeout, Test connection.
* **Voice:** TTS voice and speed. STT end-of-utterance sensitivity.
* **Face:** accent color, orientation lock (Auto / Portrait / Landscape), mood gallery, idle and sleep behavior, transcript toggle, debug metrics overlay.
* **Camera:** mode (off / on request / continuous), interval ms, front/back, permission and vision-model status (with the projector download).

### H. Camera and vision (images and video frames) — rev 3.3, REQUIRED
The AI can see through the iPhone camera, with the local model or the remote LLM, whichever answers the turn. What it sees is part of the voice conversation: a captured image or a set of video frames is attached to the user's turn and stays in context for follow-up questions.

* **Camera mode (setting):** `off` | `onRequest` (default) | `continuous`, and camera `front` (default) | `back`. The camera runs only while the mode is not `off`, the app is in the foreground and the active model can see.
* **On request (`onRequest`), "tell the AI to look":** the user asks in their own words ("look at this", "what am I holding?", "read this for me"). The model decides to use the `look` tool (section 4I); the tool takes the newest camera frame (512 px) and returns it as an image result, which is attached to the user turn before the reply is generated. The `look` result says, with the image, that it is what the camera saw when the model looked (kept in the result, not the system prompt, so the cached prompt prefix stays stable).
* **Continuous (`continuous`), "video":** a frame is taken every **N ms** (setting `intervalMs`, 50–5000, default from the V05 measurement). Every frame is encoded by the vision encoder as it arrives, so a turn only pays the LLM prefill. When the encoder cannot keep up, the newest frame wins (drops counted). Each user turn gets the frames since the previous reply ended (at most the last 10 s): `frames = min(frames in window, FrameWindow.maxFramesPerTurn (3), imageBudget / tokensPerFrame)`, evenly spaced across the window, newest always included; `tokensPerFrame` is the measured value of the last encode. The context is the model's own size (see Memory, Context size) and `imageBudget` is 774 image tokens (3 x 258, the projector's largest image), so a turn carries up to 3 sharp 512 px frames (~192 tokens each for 4:3): fewer, sharper frames rather than many small ones. The V05 measurement records, per interval, the encoded frames per second, the frames delivered per turn and the time to first token.
* **Image sizes:** an on-request image is downscaled to a longest side of 512 px (up to ~256 image tokens on Qwen3.5: 16 px patches, 2x2 merge); a continuous frame to 512 px as well (about 192 image tokens for 4:3). The embedding cache holds the whole 10 s window (60 frames x 200 tokens x n_embd x 4 bytes, sized from the frame size) and the JPEG cache (remote) the window's JPEGs.
* **Continuous frame-rate table (V05, measured by `validation/v05.sh` on the iPhone, default model, real sensor, 10 s per interval while listening):** the default `intervalMs` is the smallest interval with no drops. The block below is pasted from `docs/ai/evidence/V05/V05-rates.json` after a passing device run.
<!-- V05-rates:begin -->
| interval ms | capture fps | encoded fps | drops/s | encode ms mean | encode ms p50 / p95 | frames/turn | ttft ms |
|---|---|---|---|---|---|---|---|
| 2000 | 0.5 | 0.5 | 0 | 692 | 654 / 789 | 3 | 9301 |
| 1000 | 1 | 0.62 | 0.38 | 1632 | 1571 / 2369 | 3 | 7767 |
| 500 | 2 | 0.75 | 1.25 | 1841 | 1257 / 4180 | 3 | 9248 |
| 200 | 5 | 0.75 | 4.25 | 1778 | 1232 / 4076 | 3 | 10620 |
| 100 | 10 | 0.62 | 9.38 | 1703 | 1298 / 3217 | 3 | 10357 |

Default interval: 2000 ms (smallest interval with no drops). Measured on an iPhone 13 Pro Max (Qwen3.5 2B, the automatic context size, 512 px frames, real sensor); a 512 px encode takes ~0.6 s at low duty and 1.3-1.9 s sustained. Frames per turn are 3 (the cap). Speech was measured right after the table with capture at the default interval: 0 pauses and 0 underruns over 24 s of audio (at serious the thermal policy decodes the reply first, then speaks it).
<!-- V05-rates:end -->
* **Context:** only the newest image set (the latest on-request image, or the latest turn's frames) stays in the prompt as images; older image turns become the text `(camera image)`. `PromptFitter` counts image tokens; the newest image set is protected like the newest user turn; older history is dropped first.
* **Vision models (PocketPal port):** a model can see when it has a paired projector (`mmproj` GGUF).
  - Catalog entries carry an optional `mmproj {hfRepo, hfFilename, sizeBytes, sha256}`; the default Qwen3.5 2B entries get `bartowski/Qwen_Qwen3.5-2B-GGUF/mmproj-Qwen_Qwen3.5-2B-f16.gguf` (668 MB).
  - Hugging Face: `mmproj` files are no longer discarded. A repo with mmproj files is a vision repo; its models get a default projector picked PocketPal's way (the only one; else exact quant match; else closest higher-quality quant; else highest quality), except that a `bf16` projector is passed over while an `f16` or `f32` one exists (so the pick agrees with the pinned catalog projector), downloaded after the model through `ModelDownloader` (sha256 required) and stored next to it. Deleting a model deletes its projector when no other model uses it.
  - The fit check counts model + projector + the measured encoder compute buffer. Until V02 measures it, the encoder buffer is the constant `MemoryEstimator.visionEncoderBufferBytes` (300 MB placeholder); `ModelFit.classify(..., withVision: true)` and `ModelCatalog.fit(..., withVision: true)` add projector + buffer. The projector is loaded when the camera mode is turned on and freed when it is turned off, on model swap and on background park. A model without a projector shows the camera modes disabled with the reason.
* **Local inference (mtmd, already in the bundled llama.cpp b10549):** images are RGB bitmaps (`mtmd_bitmap_init`) from the camera's pixel buffers, with no file or JPEG step. The mtmd context runs on the GPU with `warmup=false` (the Qwen-VL warmup ignores the token limit and would size the encoder for a 1472 px image). The prompt is rendered with one media marker per image (a random marker chosen at launch, as llama-server does, so transcript or persona text can never contain it), tokenised with `mtmd_tokenize`, and prefilled chunk by chunk; an image whose embedding is already cached is decoded with `mtmd_helper_decode_image_chunk`. Positions are tracked separately from token counts (M-RoPE: an image advances the position by its grid size, not its token count). Prefix reuse and both checkpoints work on the chunk sequence, keyed by the image id.
* **Remote LLM:** images and frames go to whichever LLM answers the turn. A user message with images is sent to the remote server as OpenAI content parts (`text` + `image_url` with a `data:image/jpeg;base64,` URL, a JPEG of the same downscaled image), with the same modes, interval and frame selection as local; on request, the remote model calls `look` through the tool layer (section 4I). A server that rejects images fails before first content, so the existing fallback answers locally with the images. In `remoteOnly` mode frames are not encoded on the phone. `scripts/mac-llm-server.sh` serves its model with `--mmproj`.
* **Camera capture:** `AVCaptureSession`, video input only, `automaticallyConfiguresApplicationAudioSession = false`, so voice processing, echo cancellation and barge-in are untouched. Frames come from `AVCaptureVideoDataOutput` (BGRA); the newest buffer is kept and converted on demand into reused buffers (vImage). The session stops on background and resumes on foreground. `NSCameraUsageDescription` is added; if permission is denied the modes stay off and the Camera settings say so.
* **Speech:** frame encoding obeys `SpeechPriority.llmShouldYield` like LLM decoding, so TTS stays real-time.

### I. Tool calling (rev 3.3; `look` is the first tool)
A general tool layer: one set of types, one registry and one execution loop, with each model family's **native** tool-call format plugged in behind a common wrapper. Later tools (web search, writing and running code in a sandbox, …) plug in without changing it. It works the same with the local model and the remote LLM.

* **Core types:** `Tool` (`name`, one-line `description`, argument schema: named fields string/int/number/bool/enum/array plus an optional raw `body` for long free text such as code; `sideEffects`, `requiresConfirmation`, `needsNetwork`, `concurrencyGroup`, `timeout` (default 10 s), `final`, `enabled`, `run(call, context) async -> ToolResult`; tools are not tied to the main actor and are cooperatively cancellable). Arguments are ordered (`[ToolArg]`) JSON-like values incl. objects and null, so rendered prompts are byte-stable. `ToolCall {id, name, args, body}`. `ToolResult {callID, kind: ok|error|timeout|refused|cancelled, text?, images, final}`; text is trimmed to the tool's token budget (truncation noted). A tool with `requiresConfirmation` is refused until a confirmation step exists.
* **Parallel calls:** one assistant step may request several calls; they run concurrently (a task group, each with its own timeout and cancellation), and all results are returned together before the next step. Calls whose tools share a `concurrencyGroup` never overlap. Families whose format allows only one call per step (Llama 3.2, Gemma 3) call one tool per round.
* **Conversation history:** tool calls and tool results are conversation entries like user and assistant turns: an assistant entry carrying its `toolCalls`, then one `tool` entry per result (`callID`, kind, text, images). The assistant step stores its call text once (`toolCallText`: verbatim what the local model generated, or the canonical rendering); renderers use either that text or the structured calls, never both. They are kept, windowed and collapsed like other turns (a user turn with its tool steps and the final reply is one turn for the history window; older images collapse; long text stays trimmed) and rendered into every later prompt in the active format.
* **Formats (the wrapper):** `ToolFormat` is the per-family adapter. It (1) renders the tool definitions into the system prompt (through the model's own Jinja template with `tools` when the template supports it), (2) renders past calls and results into history (the template's `tool_calls` / `tool` role, or the family's own markup), (3) parses calls from the streamed reply incrementally, before any of that text is spoken, (4) provides a grammar that constrains a call to its valid syntax and the tool's schema, and (5) says whether a tool result can carry images (if not, result images are attached to the next user-side message as media markers). Adapters:
  - **Qwen3.5** (`<tool_call><function=name><parameter=p>…</parameter></function></tool_call>`, results in `<tool_response>`),
  - **Hermes JSON** (Qwen3 and other ChatML models: `<tool_call>{"name":…,"arguments":{…}}</tool_call>`),
  - **Llama 3.x** (JSON call `{"name":…,"parameters":{…}}`, results in the `ipython` role),
  - **LFM2** (`<|tool_call_start|>[name(arg=…)]<|tool_call_end|>`, results in the `tool` role),
  - **OpenAI API** (remote: `tools` in the request, streamed `tool_calls` deltas, `tool` role messages; parallel calls native),
  - **Gemma 3** (no tool tokens; Google's documented function-calling convention: a fenced `tool_code` block with a Python-style call, results in a fenced `tool_output` block),
  - **Compact fallback** only for templates of unknown families with no native format: `[call:name k=v]` lines plus an optional body block ending in a random per-call marker.
  The adapter is chosen from the model's GGUF template and architecture (logged; overridable per model in settings), the remote one from the server path. Adding a family = adding one adapter.
* **Deciding to call: the model's own native tool calling.** The model sees the enabled tools through its own chat template (or its family's documented convention) and decides itself, writing the call in its native format at the start of its reply. On a turn with tools enabled the first pass is not prefilled with the mood tag, so the model can open a call as it was trained to; before anything is generated the app reads the model's own scores for the first position: if its top choice is the format's call opener (Qwen3.5 `<tool_call>`, LFM2 `<|tool_call_start|>` — single tokens; for multi-token openers, the opener's first token) the model writes the call; otherwise `[mood:` is prefilled and the reply proceeds as today, so the mood tag stays guaranteed and nothing is generated and undone (recurrent models cannot roll back a token). A call the model writes later in a reply (after prose) is still parsed and executed and the reply continues with its result; already-spoken text stays; the spoken reply after the tool results starts with its mood tag as usual. Once a call opener is generated, the rest of the call is grammar-constrained to valid syntax, real tool names and schema-valid arguments (as llama-server's lazy grammar does); the format and the choice stay the model's. Parallel calls are the model's own multiple calls in one step. If `look` misses its acceptance, the fix is in the tool descriptions and the system prompt, following the model family's own guidance — no separate decision layer.
* **Loop:** decide -> calls (in parallel) -> results into history -> decide again unless every result is `final`, up to `maxToolRounds` (3) -> the normal spoken reply, starting with its mood tag. While tools run the face is `.thinking`; a barge-in or backgrounding cancels running tools (`cancelled`).
* **Never spoken:** call markup, labels and raw results never reach TTS or the face; the transcript shows tool steps as compact lines.
* **Offline:** a tool that needs the network goes through `NetworkGate`; a refused call returns `refused` with the reason.
* **Acceptance for `look` (default model, iPhone):** the 12-phrase core set 12/12; a held-out set of at least 30 phrases (paraphrases, follow-ups, near-misses such as "see you later", "look up the capital of Peru") at least 90% correct with at most 1 false `look`; the decision adds at most 150 ms to the time to first token on a non-visual turn; the same sets through the remote LLM (OpenAI adapter) at least 90%.

### J. Saved conversation and memory (rev 3.4)

The full design is `docs/ai/context-plan.md` (rev 6). The decisions:

* **One timeline that never ends.** Every user utterance and every reply is saved on the iPhone as a text row with its own id, a running number (`seq`), the time, and for replies the mood, model and route. Raw rows are never deleted or rewritten by compaction. No audio and no pictures are saved (a picture turn is saved as its text only).
* **Store:** system SQLite with FTS5 (`porter unicode61`), WAL, at `Application Support/timeline/timeline.sqlite`, protected until first unlock, included in the device backup, never uploaded. One actor (`TimelineStore`) owns the connection; the pipeline talks to `TimelineRecorder`, which numbers rows synchronously and writes them in order off the turn's path.
* **When a row is written:** the user row when the utterance is accepted; the reply row at the end of its generation. A reply cut by a barge-in is saved with the part generated so far, flagged `interrupted`, and does not join the live conversation.
* **Restore:** at launch the live conversation is rebuilt from the rows after the last reset marker (interrupted replies skipped), through the same append path as live turns. Live messages carry the id, time and `seq` of their row; merged utterances keep the first row's.
* **Reset chat** writes a marker row and empties the live conversation; nothing saved is deleted. **Erase memory** (Settings → Memory, two steps) deletes every saved row, note, summary, fact and vector and empties the live conversation.
* **Settings → Memory tab:** what is saved (turn count, first date, size) and Erase memory. There is no switch that turns saving off.
* **Search (T02):** one function, `TimelineSearch.search(query, from, to, limit, excluded rows)`. Full text is FTS5 BM25 with the query built in code (stop words dropped, every term quoted, OR-joined, prefix match on the last term). Meaning is the embedding model `bge-small-en-v1.5` Q8 (37 MB, pinned by sha256, its own llama model and context on 2 CPU threads, CLS pooling): every saved turn of three words or more gets a 384-float vector, and a query scans them with Accelerate. The top 30 of each are fused by reciprocal rank (k = 60); a hit comes with the turn next to it. Rows already in the prompt are never returned. Without the model, or for rows that have no vector yet, full text answers alone.
* **The search model** is not a chat model: it never appears in Brain. It is downloaded in the background once the three core models are there, only when the network gate allows (offline it stays "not downloaded", one attempt per launch), and Settings → Memory shows its state with Download and Remove. It is loaded in a break, freed on a memory warning and in the background, and gives way to the chat model: it is freed before a chat model loads (a model load is not a break) and comes back in the next break only when it fits beside that model (the fit log line says `search=hybrid` or `search=full-text`).
* **Idle work (T02):** `IdleWork` runs background jobs one at a time in the breaks of the conversation (app active, LLM not generating, TTS done synthesising, no turn). It stops for speech, a confirmed barge-in, a tap, Reset, a model or persona change, and when the app leaves the foreground; it pauses in Low Power Mode. Stopped work keeps its progress. The first job writes the search vectors.
* **Built on this (context plan items T03–T05, C01–C04):** automatic recall on every turn, the `search_memory` tool, the scaled history window with background compaction, and day and period summaries (every two weeks or every month) built from the raw turns.

### G. Verification harness (DEBUG only) — H01 refinements
- Harness commands run concurrently (one Task each); responses carry in-app monotonic `startMs`/`endMs`; re-delivered command ids (devicectl copy retries) are ignored. Long work uses `startJob` + `await{id,timeout}`.
- All logging goes through `VLog.logger(category)` (`VLogger`): every field is `.public`, and in DEBUG each line is also appended to `Documents/harness/logs/<launchID>.log` (survives relaunch; write failures buffer in a memory ring). `os.Logger` must not be constructed elsewhere (`scripts/lint-logging.sh`).
- UI is driven through `.harnessControl(id:action:)` / `.harnessControl(id:text:)` (`ui_action`, `ui_set_text`, `ui_tree`); `scripts/lint-controls.sh` enforces declaration of every control.
- `-VolocalOffline 1` kills all URLSession traffic in-process (`blockedAttempts`/`blockedHosts` in `state.net`); a boot with models on disk must record 0.
- Hosted unit tests never load models or start the harness (`Harness.isTestHost`).
- Dev-only models for per-architecture checks: `scripts/dev-models.json` + `scripts/fetch-dev-models.sh` (on-device `fetch_model`, SHA-256 verified). `CONFIG=Perf` selects the optimised Debug-flavoured build.

- A04b decision: the chat template is taken from the loaded GGUF automatically (swift-jinja first; `llama_chat_apply_template` only for exactly-known templates; then sniffed preset; then ChatML), verified by tokenizing its control markers with the model's own vocab; GGUFs are structurally validated in Swift and read under a crash-loop sentinel before llama sees them; metadata is cached and not re-read at launch. Qwen3.5 thinking is the template's `enable_thinking` kwarg (on opens `<think>` in the prompt).
