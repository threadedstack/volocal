# F02 Mood expression table: evidence

## Built
- `Volocal/Face/MoodExpressions.swift`: `MoodExpressions.params(for:)` (exhaustive switch over all 33 `Mood` cases, intensity-2 baseline `ExpressionParams`), `MoodMeta {settleMs, extras, defaultBlinkRate}` via `MoodExpressions.meta(for:)`, and `Mood.expression(intensity:)` / `Mood.meta` (intensity 1/3 from F01 `scaled(by:)`). Settle times 160/250/280/380 ms by mood class (inside the F01 spring range 150-400).
- `VolocalTests/MoodExpressionTests.swift`: 5 tests (33 moods valid at intensities 1-3 + pairwise distance, intensity monotonic from neutral, extras only where designed, meta in spring range, signature features for angry/sad/sleepy/asymmetric/embarrassed/scared/love/thinking/surprised/silly/lonely).
- `validation/f02.sh`: MoodExpressionTests on the iPhone, deploy, `wait_ready`.

## Proof
- iPhone 13 Pro Max, `validation/f02.sh` (PASS, 109 s): `F02-cases.txt` (5 cases passed, 0 failures), `F02-pairwise.txt`: `[mood] min pairwise distance=1.0703257 pair=neutral/attentive moods=33` (threshold 0.3, per-field range-normalised), `F02-deploy.log`, `F02-wait-ready.json` (`ready:true`, `blockedAttempts:0`).
- Simulator run (`test-changed.sh --sim`) passed 139 tests, then `test-changed.sh --gate` on the iPhone passed every changed suite (221 tests, 0 failures), including MoodExpressionTests.

## Gaps
- Plan step "`face_state.target` values match table after `set_mood`" needs the `face_state`/`set_mood` harness commands that F03 adds. Recorded as gaps.md row 35 (DEPENDENCY, owner F03, open).
