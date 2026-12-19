# Volocal (threadedstack fork) — Claude Operating Guide

## Ownership & working rules (from the user — non-negotiable)
- Claude **fully owns** this repo and makes all decisions. Do not ask the user questions, do not hand them tasks or manual steps.
- The user's only role is saying *what* to build. Claude builds it end to end: install missing tools (brew, gems, SPM, etc.), build, deploy to the device, verify.
- If something is missing, install or create it. Never block on the user.

## Project
- Fork of `fikrikarim/volocal` → `origin` = `github.com/threadedstack/volocal`. Swift / SwiftUI / XcodeGen (`project.yml`), iOS 17+.
- Base spec: `docs/ai/initial-spec.md`. Amendments below **override** it.
- Reference implementation to borrow from: **PocketPal AI** (`a-ghorbani/pocketpal-ai`), cloned at `../pocketpal-ai` (React Native/TS). Port its ideas/features into native Swift — model management/downloads (HF), chat templates, completion params, persona/"pals" system prompts, remote-server support, etc.

## Spec amendments (already merged into `docs/ai/initial-spec.md` rev 2 — keep that file updated with every new decision)
0. **Core focus: ALL AI (STT, LLM, TTS) runs locally on the iPhone.** Remote LLM is optional/secondary with local fallback.
1. **LAN = Tailscale, configurable.** Remote-LLM endpoint is fully user-configurable; default targets the Mac on the tailnet. Nodes: Mac `lances-macbook-pro` = `100.119.72.125`; iPhone `iphone-13-pro-max` = `100.94.211.17`.
2. **Persona prompt is user-customizable** (editable in Settings, persisted, with reset-to-default; support multiple saved personas à la PocketPal pals). The mood-tag instruction must still be enforced/appended so the face keeps working.
3. **The thinking LLM is user-customizable** — choose/download local GGUF models and choose remote model name/endpoint; not hard-coded.
4. **Mood & face are THE core feature.** Expand far beyond the 6 spec moods to a wide range of moods/expressions (e.g. sad, angry, confused, sleepy, excited, embarrassed, skeptical, love, scared, bored, proud, mischievous, …), with smooth interpolation between expressions, intensity, and richer eye/lid/brow/mouth parameters. Prompt + parser must support the full vocabulary.

## Hardware / environment
- Test device: **iPhone 13 Pro Max (iPhone14,3, 6 GB RAM)**, connected & paired (`xcrun devicectl list devices`). Physical device required (no ANE in Simulator).
- Tools: Xcode, XcodeGen (`brew install xcodegen`), fastlane via Bundler, Tailscale CLI at `/usr/local/bin/tailscale`.
- Regenerate project after changing `project.yml`: `xcodegen generate`.

## Constraints carried from base spec
- No WKWebView; face is pure SwiftUI `Canvas`/`TimelineView`, no per-frame heap allocations.
- Offline-first: must boot and converse in Airplane Mode; remote LLM is optional with automatic local fallback.

## No deferrals (non-negotiable, from the user)
- Nothing in the spec or in a work item's scope may be deferred, skipped, descoped or left "for later". Every item is finished completely, inside that item, before it is committed.
- "Remaining gaps" are not an acceptable outcome. If something seems hard or blocked, find a way to do it; never record it as deferred.
- The only allowed hand-off is a plan dependency where a later plan item *explicitly owns* that exact behavior. Every such hand-off must be listed in `docs/ai/gaps.md` with its owner item, and the owner item must close it and check it off. Phase 4 fails if any row in `docs/ai/gaps.md` is open.
- Only do what the user asked. Don't add scope and don't drop scope.

## Validation rule (non-negotiable)
- Building to the device and validating there is **part of Claude's work and must be an explicit step in every plan and every work item** (build → install → exercise → evidence → done).
- Every feature/function must be validated **directly on the connected iPhone** — build, install, launch, exercise, check logs/screenshots. No simulator, no "it compiles" substitutes. There is no alternative.
- Signing: team **Threaded Stack (`592V279XBW`)**, bundle id `com.threadedstack.volocal`, automatic signing with `-allowProvisioningUpdates`. No other configuration needed.
- Device id: `3D3E58F9-30DF-581B-8251-D89C9A52B24B`. Build: `xcodebuild -project Volocal.xcodeproj -scheme Volocal -destination 'id=<device>' -derivedDataPath build/DerivedData -allowProvisioningUpdates build`; install/launch via `xcrun devicectl device install app` / `device process launch`.
- Use every available resource and finish the task. Always complete it.
