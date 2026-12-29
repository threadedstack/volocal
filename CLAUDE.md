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
- Test device: **iPhone 13 Pro Max (iPhone14,3, 6 GB RAM)**, connected & paired (`xcrun devicectl list devices`). Physical device required for anything using the models or hardware (no ANE in Simulator); see the Simulator vs iPhone split.
- Tools: Xcode, XcodeGen (`brew install xcodegen`), fastlane via Bundler, Tailscale CLI at `/usr/local/bin/tailscale`.
- Regenerate project after changing `project.yml`: `xcodegen generate`.
- Debug harness commands are registered in `Volocal/Debug/HarnessCommands*.swift` (`h.register("<name>")`, one file per area); run one with `scripts/device.sh cmd <name> '<json>'`.

## Constraints carried from base spec
- No WKWebView; face is pure SwiftUI `Canvas`/`TimelineView`, no per-frame heap allocations.
- Offline-first: must boot and converse in Airplane Mode; remote LLM is optional with automatic local fallback.

## No deferrals — absolute (from the user)
- Everything in the spec and in a work item's scope gets implemented. Deferring for no reason, because it's large or hard, or for any other excuse is **not allowed** and will be called out. Large tasks are broken into sub-tasks and finished one at a time, inside the item.
- Only two legitimate exceptions exist (the first is recorded in `docs/ai/gaps.md` with the reason):
  1. **Blocked by a dependency.** It truly can't be built until another work item lands. The row names that item, and that item must implement it and mark the row done with evidence.
  2. **Doesn't make sense.** It's genuinely meaningless or wrong for this project, or the user didn't ask for it. It gets **removed completely**: code, checks, plan, spec, gaps rows and evidence. No "removed" row, no justification note, no "the app never does X" line anywhere.
- No simulation in place of the real thing, no workarounds and no "later". An item isn't done until every acceptance criterion is implemented and proven on the iPhone (Simulator runs are for development only, see the validation rule).
- Do exactly what the user asked, nothing more and nothing less.

## How to take a message (from the user, 2026-12-23)
- **A question gets an answer in text and no tool calls.** If the message asks something, answer it first, completely, without running anything. Tools are for what the message explicitly tells Claude to do.
- **An instruction gets done exactly as given**, nothing more and nothing less. When a new message arrives during work, check the work already in flight against it and stop anything that contradicts it before replying.
- `scripts/hooks/prompt-rules.sh` (a `UserPromptSubmit` hook in `.claude/settings.json`) puts these rules in front of every message.

## Order of work (from the user, 2026-12-23)
- **Review first, then test, once.** Code → adversarial review → fix → re-review until it passes → `scripts/review.sh pass "<who, verdict>"` → the tests and the iPhone check, one time, on the reviewed code. Never run the validating tests or the iPhone check on code a reviewer has not passed. Quick compile and Simulator runs while writing the code are fine.
- **The adversarial review checks scope first (from the user, 2026-12-23).** The reviewer traces every new or changed behaviour, setting, limit, policy, timeout, wait and check to a request from the user or a line of the spec. Anything that can't be traced fails the review and is taken out before tests run. Nobody adds features the user didn't ask for.
- The gate is mechanical: `scripts/test-changed.sh` and `scripts/validate-changed.sh` refuse an iPhone run in a lane, and `scripts/lane.sh integrate` refuses the merge, unless `scripts/review.sh check` says the lane's current changes are the reviewed ones. Any edit after the review needs a new review.
- **Split the work at the start.** Before the first line of code on a multi-item task, list which items (or parts of items) do not depend on each other and start a sub-agent in its own lane for each. Never work a chain of items alone while others could be moving. Waiting for the phone is never a reason to do nothing: something else is always being built or reviewed.
- **One hour stuck = hand it off.** An item that has not merged after an hour of trying goes to its own sub-agent, the user gets one line saying what blocks it, and the rest keeps merging.
- **Merge watchdog.** Every session that runs a multi-item task starts a 30-minute scheduled check (CronCreate) at the beginning: time since the last merge to main, which agents are alive (transcript timestamps, commits), what is waiting. At 45 minutes without a merge it re-splits the work or unblocks it; at 60 minutes it tells the user in one line.

## App first (from the user)
- The job is building the app. Most effort goes into the feature code: read the surrounding code, design carefully, write working code the first time. Then add only the tests that validate the code just written, plus a short on-device check that the feature works. No test ceremony, statistics harnesses or evidence beyond what shows the feature works.

## Merge rule (from the user, 2026-12-21)
- Every new feature ships with its own checks (tests/validation for that feature), and every check relevant to it must pass on the iPhone before it merges. A failing check blocks the merge (`lane.sh integrate` enforces it).
- **Batches: a failing item is dropped, the rest merges.** Finished items are validated together in one iPhone session. If an item's check fails, that item is taken out of the batch and everything that passed merges right away; the dropped item is fixed in app code and joins the next batch. One failure never holds back the others. **Nothing that passed is run again:** each check runs once per batch; when an item is dropped, the checks that passed keep their pass (`scripts/checks.py record`) and the rest merges without any re-run.
- **A failing check gets fixed, and it gets fixed in the app code.** Blocking the merge isn't the end of it: find why the app fails the check and change the app until it really passes. Never make a check pass by loosening, rewording or deleting it. This holds whoever's change exposed the failure. (p01, r01 and f04 were deleted on 2026-12-21 and are being restored and fixed.)

## Run only what changed (from the user)
- Tests and validation checks run **only if the code they test has changed** since their last recorded pass. If it hasn't changed and the last run passed, don't run it again.
- Use `scripts/test-changed.sh` for XCTest suites and `scripts/validate-changed.sh` for `validation/<name>.sh` checks (`--sim` / `--gate` modes, see the validation rule). Both use `scripts/checks.py`, which takes each check's transitive Swift dependency closure, compares a fingerprint against `validation/passes/` (`<check>.fp` = iPhone pass, `<check>.sim.fp` = Simulator pass), and records each pass.
- **Checks are fast because they are written well (from the user, 2026-12-25): validating a change never needs more than 30 minutes in total**, build included. That is a requirement on how the checks are written, not a cutoff: nothing kills a check or fails it for its running time, and no script or suite has a time limit of its own. Keep checks lean: relaunch the app (a cold model load) only when cold start is what's being tested, use the fewest repetitions that prove the criterion (3, not 12), no fixed sleeps where a harness wait exists, no long-duration runs inside an item's validation. Every test must assert a real acceptance criterion or a real bug; delete tests that only restate implementation or duplicate another test. A run that takes longer than that means a check is badly written or the app hangs: find which and fix it.
- **No hours-long thermal runs (from the user, 2026-12-23).** Never spend hours on the device heating the phone up and cooling it down: no thermal warm-up/cool-down or soak loops in any check, plan or spec. Measure on the phone as it is.
- **Never hours on the phone (from the user, 2026-12-23).** A quick fix can be made and proven on the phone right away. A fix that takes an hour or more goes to a separate sub-agent and does not block the rest of the work from merging.
- Every validation script declares what it covers with `# covers: <paths>` header lines. Scripts that use the mic, speaker, LLM or TTS also add `# serial-audio`, so they never overlap. Other scripts run concurrently in one install session.

## Validation rule (non-negotiable)
- Building to the device and validating there is **part of Claude's work and must be an explicit step in every plan and every work item** (build → test → exercise → evidence → done).
- **Every feature is proven on the connected iPhone before it counts as done.** No "it compiles" substitutes.
- **Simulator vs iPhone split (approved by the user 2026-12-20).** The single iPhone is the bottleneck, so development checks that don't need real hardware run in the iOS Simulator:
  - A check is tagged `target: sim` (test file line `// target: sim`, validation header `# target: sim`) **only if** it needs none of: the on-device models (STT/TTS/LLM, ANE, Metal LLM perf), real audio I/O (mic, speaker, AEC, routes, Bluetooth, interruptions), thermal or memory pressure, lock state, keep-awake/idle, or performance/latency/allocation numbers. Pure logic, parsing, persistence, settings/navigation UI, face rendering correctness, and the remote client against the Mac server qualify. **Untagged = device.** When unsure, leave it device.
  - **Builders may use the iPhone to fix things** (from the user, 2026-12-23), taking `scripts/device-lock.sh` like everyone else.
  - In a lane: `scripts/test-changed.sh --sim` and `scripts/validate-changed.sh --sim` run sim-tagged checks in that worktree's own simulator (`scripts/sim.sh`, `VOLOCAL_TARGET=sim scripts/device.sh ...`), with no device lock. Device-tagged checks still run on the iPhone with the device lock.
  - **Wave gate:** after a wave integrates, one batched iPhone run on main: `scripts/test-changed.sh --gate` and `scripts/validate-changed.sh --gate` re-run **every** changed check, sim-tagged ones included, on the iPhone. An item is not done until its checks have passed on the iPhone there. A Simulator pass alone never closes an item or a gaps row.
- **Taking the device lock resets the phone.** `scripts/device-lock.sh acquire` runs the harness command `phone_reset` once the lock is granted (and `release` runs it before the lock is removed): settings, the chat, saved memory (timeline, notes, summaries, index), rules, personas and every debug toggle go back to a fresh install's; downloaded models and the selected model, knowledge packs, dev models and the keys stay. It prints `PHONE RESET: ...` or `PHONE NOT RESET: <reason>` (exit 2). Checks still restore what they change, so a run does not depend on it.
- Signing: team **Threaded Stack (`592V279XBW`)**, bundle id `com.threadedstack.volocal`, automatic signing with `-allowProvisioningUpdates`. No other configuration needed.
- Device id: `3D3E58F9-30DF-581B-8251-D89C9A52B24B`. Build: `xcodebuild -project Volocal.xcodeproj -scheme Volocal -destination 'id=<device>' -derivedDataPath build/DerivedData -allowProvisioningUpdates build`; install/launch via `xcrun devicectl device install app` / `device process launch`.
- Use every available resource and finish the task. Always complete it.
