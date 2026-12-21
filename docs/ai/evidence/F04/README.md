# F04 RobotFaceView: evidence (builder, Simulator only)

## Built
- `Face/RobotFaceView.swift`, `Face/FaceShapes.swift`: TimelineView(<=60 fps) + Canvas on black; glowing eyes (layered alpha glow, no live blur), lids as clipped black quads, brows, pupils, mouth; reused `FaceScratch` paths.
- `Face/FaceHolder.swift`: interim driver (F03's FaceController replaces it): ExpressionSpring toward `Mood.expression(intensity:)` on pipeline mood events and `set_mood`, mouth from speaker output level, blink/drift.
- `App/FaceHomeView.swift`, `App/ContentView.swift`: the face is now the main screen (full screen black). Tap opens the chat view (old PipelineView) as an overlay with a button back; metrics overlay is hidden on the face.
- Harness: `set_mood`, `show_chat`, `face_snapshot` (corner pixels + eye luminance), `fps` (Canvas-closure render rate, p95, dropped %, allocs/frame vs empty-Canvas baseline via `malloc_logger`, heap growth, prefill/decode windows with `withLLM`), state section `face`.
- `VolocalTests/FaceRenderTests.swift` (sim): corners #000000, eye luminance, 8 moods render differently.

## Proof so far
- Simulator: FaceRenderTests + UIRegistryCompletenessTests pass; `test-changed.sh --sim` 198 tests, 0 failures. `F04-sim-render-montage.png` shows 8 moods rendered (angry red, sad, sleepy, surprised, love pink, skeptical asymmetric).
- NOT yet run on the iPhone (owner order: reviewer does the single iPhone run). Run `validation/f04.sh` (Perf build): snapshots, set_mood, fps idle / speaking / LLM prefill+decode with the plan thresholds.
