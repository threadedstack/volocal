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

## No deferrals — absolute (from the user)
- Everything in the spec and in a work item's scope gets implemented. Deferring for no reason, because it's large or hard, or for any other excuse is **not allowed** and will be called out. Large tasks are broken into sub-tasks and finished one at a time, inside the item.
- Only two legitimate exceptions exist, and both must be recorded in `docs/ai/gaps.md` with the reason:
  1. **Blocked by a dependency.** It truly can't be built until another work item lands. The row names that item, and that item must implement it and mark the row done with evidence.
  2. **Doesn't make sense.** It's genuinely meaningless or wrong for this project. It gets **removed** from the plan/spec with a written justification, not called "deferred".
- No simulation in place of the real thing, no workarounds and no "later". An item isn't committed until every acceptance criterion is implemented and proven on the iPhone.
- Do exactly what the user asked, nothing more and nothing less.

## Run only what changed (from the user)
- Tests and validation checks run **only if the code they test has changed** since their last recorded pass. If it hasn't changed and the last run passed, don't run it again.
- Use `scripts/test-changed.sh` for XCTest suites and `scripts/validate-changed.sh` for `validation/<name>.sh` checks. Both use `scripts/checks.py`, which takes each check's transitive Swift dependency closure, compares a fingerprint against `validation/passes/`, and records each pass.
- Every validation script declares what it covers with `# covers: <paths>` header lines. Scripts that use the mic, speaker, LLM or TTS also add `# serial-audio`, so they never overlap. Other scripts run concurrently in one install session.

## Validation rule (non-negotiable)
- Building to the device and validating there is **part of Claude's work and must be an explicit step in every plan and every work item** (build → install → exercise → evidence → done).
- Every feature/function must be validated **directly on the connected iPhone** — build, install, launch, exercise, check logs/screenshots. No simulator, no "it compiles" substitutes. There is no alternative.
- Signing: team **Threaded Stack (`592V279XBW`)**, bundle id `com.threadedstack.volocal`, automatic signing with `-allowProvisioningUpdates`. No other configuration needed.
- Device id: `3D3E58F9-30DF-581B-8251-D89C9A52B24B`. Build: `xcodebuild -project Volocal.xcodeproj -scheme Volocal -destination 'id=<device>' -derivedDataPath build/DerivedData -allowProvisioningUpdates build`; install/launch via `xcrun devicectl device install app` / `device process launch`.
- Use every available resource and finish the task. Always complete it.
