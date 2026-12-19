# Project Spec: Volocal Fork — On-Device Voice Companion with Expressive Robot Face

> Revision 2 (2026-12-19). Supersedes revision 1. Fork: `threadedstack/volocal` (from `fikrikarim/volocal`).

## 1. Objective
Turn Volocal (Swift, SwiftUI, XcodeGen, iOS 17+) into an offline-first conversational AI companion with an expressive robot face, running **all AI on the iPhone**.

1. **Run everything on the phone (the main goal).** Speech-to-text (STT), the LLM and text-to-speech (TTS) all run on the iPhone by default. Keep Volocal's real-time voice loop: `SharedAudioEngine` → `Parakeet EOU` STT → LLM → `MoodTagParser` → `SentenceBuffer` → `PocketTTS`, with barge-in and hardware echo cancellation.
2. **The expressive face is the core feature.** Build a native SwiftUI `Canvas` robot face with a **wide range of moods and expressions**. It blends smoothly between them and reacts in real time to pipeline state, audio level and mood tags from the LLM.
3. **Users can customize the brain.**
   - Pick or download the on-device LLM.
   - Write and save personas (system prompts).
   - Optionally use a remote OpenAI-compatible server over **Tailscale**. This is secondary and always falls back to the phone.
4. **Borrow from PocketPal AI.** Rewrite the relevant features of `a-ghorbani/pocketpal-ai` (cloned at `../pocketpal-ai`, React Native/TypeScript) in native Swift: model catalog and Hugging Face downloads, chat templates, model settings, persona profiles ("pals") and remote-server support.

## 2. Constraints & Target Hardware
* **Target device:** iPhone 13 Pro Max (A15 Bionic, **6 GB RAM**, iPhone14,3). It is connected and paired for development. A physical device is required because the Neural Engine isn't available in the Simulator. Budget model memory so STT, LLM and TTS can all stay loaded at once.
* **Toolchain:** iOS 17+, Xcode 16+, XcodeGen (installed), fastlane via Bundler.
* **No `WKWebView`:** Don't embed JavaScript or HTML face libraries. The face is pure SwiftUI `Canvas` / `TimelineView` with no heap allocations per frame, so it doesn't compete with the LLM's memory.
* **Offline by default:** The app must boot and hold full conversations in Airplane Mode: no cloud keys and no required network calls. Network is used only for optional model downloads and the optional remote LLM.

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
* `Models/`:
  * `ModelRegistry.swift` / `UnifiedModelManager.swift` (EXTEND, from PocketPal): a list of recommended GGUF models sized for 6 GB, Hugging Face search and download with progress, resume and delete, importing a local GGUF, and an active-model setting.
* `Persona/` (NEW, from PocketPal "pals"):
  * `Persona.swift`: model with name, system prompt, optional default model and sampling overrides.
  * `PersonaStore.swift`: saved and persisted personas (CRUD), active persona, reset to the built-in default.
* `TTS/`: existing PocketTTS via FluidAudio. Stays on the phone. Voice choice and rate are configurable.
* `Pipeline/`:
  * `VoicePipeline.swift` (MODIFY): emits pipeline state and runs `MoodTagParser` before `SentenceBuffer`. Also parses inline mood changes in the middle of a reply.
  * `SentenceBuffer.swift`: existing sentence splitter (splits on `.!?:;`, max 200 chars).
  * `MoodTagParser.swift` (NEW): removes `[mood:xxx]` / `[mood:xxx:intensity]` tags from the token stream.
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

protocol LLMBackend: AnyObject {
    var isReady: Bool { get }
    func streamResponse(messages: [ChatMessage], params: SamplingParams) -> AsyncThrowingStream<String, Error>
    func cancel()
}
```

* **On-device is the default and the main path.** `LocalLlamaProvider` runs the GGUF model the user picked, on the GPU via Metal. A default small model ships in the recommended list, and the app must work fully without any remote setup.
* **Customizable thinking LLM.** Users choose the active on-device model from downloaded or imported GGUFs, and can tune sampling settings for each model or persona (PocketPal-style). For remote, users edit the endpoint and model name, and can fetch available models from `GET {baseURL}/models`.
* **Remote server (optional, configurable).** Reached over **Tailscale**, not a `192.168.x.x` LAN. The default base URL is the Mac's tailnet IP `100.119.72.125` (MagicDNS `lances-macbook-pro`), and the user can fully edit it (host, port, path, key, model, timeout). Settings include a "Test connection" button.
* **`RemoteOpenAIProvider`:** uses native `URLSession.bytes(for:)` to read Server-Sent Events (`POST {baseURL}/chat/completions`, `stream: true`). Cancels cleanly on barge-in.
* **Fallback coordinator:** in `remotePreferredWithLocalFallback` mode, if connecting or the first token takes longer than `timeoutSeconds`, cancel the HTTP request immediately, show a subtle status indicator and retry the turn on `LocalLlamaProvider`. The on-device model stays loaded so fallback is instant.

### B. Personas (customizable system prompt)
* Users can create, edit, duplicate, delete and select personas in Settings. Each persona has a name, a prompt and optional model and sampling overrides. Personas are persisted locally.
* A built-in **Default Persona** that can be reset:
  > You are a friendly, natural conversational companion running on a desk device. Keep replies short (1 to 3 concise sentences). Never use markdown, bullet points, asterisks, or emojis because your words are spoken aloud.
* **Mood instruction is always appended.** The app appends a mood-tag instruction to every persona's prompt, generated from the `Mood` enum, so the face keeps working whatever the user writes:
  > Start every reply with exactly one mood tag like `[mood:happy]`, chosen from: {all moods}. You may optionally add an intensity 1–3 (`[mood:happy:3]`) and may insert a new mood tag mid-reply when your feeling changes.

### C. `MoodTagParser`
Sits between the `LLMBackend` token stream and `SentenceBuffer`, so mood tags never reach `PocketTTS`:
1. Buffer the start of each assistant turn, up to ~32 characters or until `]`.
2. Match `^\s*\[mood:([a-z_]+)(?::([1-3]))?\]\s*`. Accept synonyms and aliases (for example `joyful`→`happy`, `mad`→`angry`); unknown words map to the closest mood or `.neutral`.
3. If it matches, send the `Mood` and intensity to `FaceController` and remove the tag before passing the rest to `SentenceBuffer`.
4. If no valid tag appears within the buffer limit, flush the text unchanged with `.neutral`, so speech isn't delayed.
5. Watch for `[mood:…]` tags in the middle of the stream too: remove them and trigger expression changes timed to where they fall in the spoken text.

### D. Audio Level Tap (`SharedAudioEngine`)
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

  Each mood has a parametric `ExpressionParams` definition. Pipeline phase is layered on top of mood, and mood can go up or down with intensity 1–3.
* **Expression parameters** (per eye where useful): eye width and height, roundness/corner radius, upper and lower lid curve, lid angle (tilt), brow position and angle, pupil/iris size, gaze offset, how fast and how often to blink, squash/stretch, wobble/tremble, glow strength, color tint, and a mouth or visor line (curve, openness, width). Optional extras per mood: tears, blush, sparkles/hearts, sweat drop, "Zzz", question mark, anger mark.
* **Transitions:** blend smoothly between `ExpressionParams` with spring or ease-out curves (about 150–400 ms, varying by mood). Moods are layered as base mood, then pipeline phase, then short reactions (blink, double-take, wince). Idle micro-movements continue during every mood.
* **Renderer (`RobotFaceView`):**
  * Pure black `#000000` background (saves power on the OLED screen and blends with the bezel).
  * High-contrast glowing shapes in a configurable accent color (default cyan/white), drawn inside `TimelineView(.animation)`.
  * Tap anywhere to toggle a minimal drawer overlay, so the default view is just the face.
  * A mood preview/test gallery in Settings to try every expression and intensity.
  * Keep the screen awake (`UIApplication.shared.isIdleTimerDisabled = true`) while the face is showing.

### F. Settings (drawer overlay)
* **Brain:** LLM mode (default on-device), active on-device model, model manager (download, import, delete, show storage and RAM use), sampling settings, chat template.
* **Persona:** list, edit, select, reset to default.
* **Remote (optional):** Tailscale base URL (default `http://100.119.72.125:8080/v1`), model name and list, API key, timeout, Test connection.
* **Voice:** TTS voice and speed. STT end-of-utterance sensitivity.
* **Face:** accent color, mood gallery, idle and sleep behavior, transcript toggle, debug metrics overlay.
