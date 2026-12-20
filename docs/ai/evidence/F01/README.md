# F01 ExpressionParams + blending math: evidence

## Built
- `Volocal/Face/FaceState.swift`: `ExpressionParams`, a POD of 39 Float lanes in five `SIMD8<Float>` (160 bytes, no refs). Fields per plan: per eye `eyeW eyeH corner upperLid lowerLid lidTilt browY browAngle pupil gazeX gazeY`; L/R deltas `dEyeH dUpperLid dLowerLid dLidTilt dBrowY dBrowAngle dPupil` (left = base + d, right = base - d via `left`/`right`); global `blinkRate blinkSpeed squash wobble tremble glow tintR/G/B mouthCurve mouthOpen mouthWidth eyeSpacing`; extras `tears blush hearts sweat zzz question angerMark sparkles`. `Field` enum (lane index), per-field `lo`/`hi`/`neutral`, `clamped()`, `isValid`.
- `Volocal/Face/Blend.swift`: `lerp(a,b,t)` (exact at endpoints), `scaled(by: intensity)` (1/2/3 -> 0.55/1.0/1.45 on the deviation from neutral, clamped), `layered(base:phase:reaction:)` (phase/reaction poses read as deviations from neutral, weighted, clamped), `ExpressionSpring` (critically damped, analytic integration so stable for any dt, `settleMs` clamped 150...400, `step(&params, target:, dt:)` in place).
- `VolocalTests/BlendTests.swift`: 15 tests.
- `validation/f01.sh`: BlendTests on the iPhone, settle log, deploy, `wait_ready`, state.

## Proof (iPhone 13 Pro Max)
- `F01-blend-cases.txt`: 15 BlendTests cases passed on the device (suite passed, 0 failures); also the full 24-suite run (349 tests, 0 failures) in `test-changed.sh`.
- `F01-blend-settle.txt`: `[blend] settle fast=173ms (min 151) slow=429ms (min 401) jitter=8-33ms` over 25 jittered runs each. Settle = every field within 2% of the step and staying there. The nominal settle times are 150/400 ms; the max exceeds nominal only by frame quantisation (one frame, <= 33 ms), as asserted (`<= nominal + 34`).
- `F01-deploy.log`, `F01-wait-ready.json` (`ready:true`, `blockedAttempts:0`), `F01-state.json`: the app builds, installs and boots with the new code (no UI change, per plan).

## Notes
- No gaps rows are owned by F01 (gaps.md has none naming it).
- Memory layout and POD-ness are asserted (`size == 160`, `_isPOD`). Per-frame allocation measurement belongs to F04/X02 (decision 7); the F01 math is value-type SIMD with no heap use.
