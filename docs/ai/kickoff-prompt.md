use a workflow

Implement the entire spec at `docs/ai/initial-spec.md` (rev 2) end to end. Follow `CLAUDE.md`. You own this repo and every decision: don't ask me questions, don't give me tasks, and install anything that's missing. Use every resource available (subagents, workflows, skills, Context7 docs, `../pocketpal-ai` source, web search). Don't stop until every spec item is implemented AND validated on the connected iPhone. YOU MUST COMPLETE IT.

Building to the iPhone and validating there is YOUR job and part of the plan. It isn't a separate step for me. Every phase, every plan item and every commit includes build → install → exercise → evidence on the device. A work item isn't done until it's proven on the phone.

## Phase 0 — Baseline on device
1. Read the spec, `CLAUDE.md`, the whole `Volocal/` source and the relevant parts of `../pocketpal-ai` (model catalog and HF downloads, chat templates, completion params, pals/personas, remote server).
2. Confirm signing: team Threaded Stack `592V279XBW`, bundle `com.threadedstack.volocal` (`project.yml` and `fastlane/Appfile`). Run `xcodegen generate`, build, install and launch the UNMODIFIED app on the iPhone (`3D3E58F9-30DF-581B-8251-D89C9A52B24B`), and confirm the existing voice loop works. Commit the signing change. Fix anything that blocks this yourself.
3. Set up an on-device verification harness you'll reuse for every feature:
   - `xcrun devicectl` install/launch/terminate
   - `os_log` / `Logger` subsystem `com.threadedstack.volocal`, streamed from the device
   - device screenshots
   - a DEBUG-only automation hook, e.g. a launch-argument or URL-scheme test mode that can inject a transcript, force a mood or phase, switch model or persona, and dump state to the log. Features can then be exercised and asserted on the phone without a human.
   - XCTest unit/UI targets run on the device with `xcodebuild test -destination id=<device>`.

## Phase 1 — Plan
Write `docs/ai/plan.md`. Break the spec into small, independently verifiable work items covering EVERY section:
- 4A: LLMBackend, local provider, remote Tailscale provider, fallback
- 4B: personas
- 4C: MoodTagParser, including intensity, aliases and tags in the middle of a reply
- 4D: RMS tap
- 4E: the full mood list, ExpressionParams, blending, renderer, extras, gallery
- 4F: Settings
- PocketPal ports: model manager, HF download, chat templates, sampling settings
- on-device memory budget, Airplane Mode operation, keep-awake

For each item list: files, dependencies, acceptance criteria, and the exact ON-DEVICE validation steps and evidence (log lines, screenshots, test results). Map each spec bullet → work item(s) so nothing is missed. Device build + validation is a required step inside every work item, and the plan is rejected if any item lacks it.

## Phase 2 — Adversarial plan review
Run independent reviewers that try to break the plan: missing spec coverage, memory blowups on 6 GB with STT + LLM + TTS loaded, audio-session/AEC conflicts, barge-in races, `Canvas` allocations per frame, SSE cancellation, fallback timing, persona prompt breaking mood tags, model-download failure and resume. Every finding gets a verdict. Fix the plan for each real one and re-review until clean.

## Phase 3 — Implement (per work item, in dependency order)
For each item: TDD where it makes sense (parser, template, config, blending math) → implement → build → install on the iPhone → exercise it through the harness → collect evidence → adversarial code review (bugs, races, leaks, spec drift) → fix → re-verify on device → commit with a clear message. Parallelize independent items, but validate on the device one at a time. Update `docs/ai/initial-spec.md` whenever a decision refines it.

## Phase 4 — Full on-device acceptance
On the iPhone, validate every spec item again end to end, including:
- Airplane Mode: full conversation with on-device STT + LLM + TTS
- switching and downloading models
- creating, editing and resetting personas, with mood tags still working
- remote mode against an OpenAI-compatible server you start on this Mac (e.g. `llama-server` or Ollama, bound to the Tailscale IP `100.119.72.125`), with a configurable URL, Test connection and automatic local fallback when you kill the server partway through a turn
- every mood at every intensity, in the gallery and triggered by the LLM, plus mood changes partway through a reply
- each phase (idle, listening, thinking, speaking, interrupted, sleepy)
- barge-in
- face frame rate and memory under load (Instruments/metrics overlay)

Write `docs/ai/validation-report.md` with evidence (logs and screenshots) for each spec item. If anything fails, go back to Phase 3 for it. Finish only when every item passes on the device, then give me a short summary.
