# G1 #1 — registry-completeness test (replaces the grep heuristic)

Gap: the only completeness check was `lint-controls.sh`, which counted lines matching Button/TextField/... against `harnessControl(id:` declarations per file. It was a grep heuristic and no unit test existed.

## What was built
- `scripts/scan-controls.py`: a real scanner. It masks comments and string literals, matches parentheses/braces, and for every interactive control construct (Button, TextField, SecureField, Toggle, Slider, Stepper, Picker, Menu, NavigationLink, TextEditor, DatePicker, ColorPicker, Link, ShareLink, ..., plus `.onTapGesture`/gesture modifiers) walks the entire modifier chain (including trailing and labelled closures). Each control must have `.harnessControl(id: "<literal>")` on that chain. It also fails on orphan `.harnessControl` calls, duplicate ids and non-literal ids, and writes `VolocalTests/Resources/control-manifest.json` (id, file, control type, kind).
- `scripts/lint-controls.sh` now runs the scanner; `scripts/test-scan-controls.sh` self-tests it against `scripts/fixtures/controls/{ok,bad}` (ok fixture passes with every id found; bad fixture is rejected with each violation class reported). `device.sh test` runs lint-logging, the scanner self-test and lint-controls first (`SKIP_LINT=1` exists only for negative-proof runs).
- `VolocalTests/UIRegistryCompletenessTests.swift` (runs on the iPhone): loads the manifest from the test bundle, renders every screen that owns controls in a real `UIWindow` (OnboardingView, `ModelStatusCard` per model type in the error state, PipelineView), then compares the live `UIActionRegistry` to the manifest both ways: every manifest control registered with the right kind (interpolated ids like `onboarding.retry.\(type.rawValue)` matched by pattern and checked per model type), every registered id present in the manifest, and every manifest file covered by a hosted screen (a new screen with controls fails until hosted).

## Commands and results
- Positive: `scripts/device.sh test -only-testing:VolocalTests/UIRegistryCompletenessTests` -> 2 tests, 0 failures, TEST SUCCEEDED on the iPhone 13 Pro Max (`G1-1-positive.txt`). Registered at runtime: onboarding.download, onboarding.retry.llm/stt/tts, pipeline.mic, pipeline.reset; manifest: the 4 declared controls.
- Scanner self-test: `scripts/test-scan-controls.sh` -> `test-scan-controls OK` (`G1-1-scanner-selftest.txt`), with the bad fixture reporting undeclared Slider, Picker, onTapGesture, orphan and duplicate id.
- Negative (device): renamed `pipeline.reset` to `pipeline.reset2` in source, ran with `SKIP_LINT=1`: test FAILED with "manifest control 'pipeline.reset' never registered" and "registered control 'pipeline.reset2' is not in the manifest" (`G1-1-negative.txt`). Source restored afterwards.
- Full suite: `scripts/device.sh test -only-testing:VolocalTests` -> 295 tests, 0 failures (`G1-1-full-suite.txt`).

## Why this closes the row
Completeness is now enforced twice: statically by a structure-aware parse of the source (no line counting), and dynamically on the device by comparing what the running views actually register to the generated manifest, in both directions, with a demonstrated failing case.
