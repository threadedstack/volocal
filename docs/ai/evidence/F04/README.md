# F04 RobotFaceView: evidence (builder, Simulator only)

## Built
- `Face/RobotFaceView.swift`, `Face/FaceShapes.swift`: TimelineView(<=60 fps) + Canvas on black; glowing eyes (layered alpha glow, no live blur), lids as clipped black quads, brows, pupils, mouth; reused `FaceScratch` paths.
- `Face/FaceHolder.swift`: interim driver (F03's FaceController replaces it): ExpressionSpring toward `Mood.expression(intensity:)` on pipeline mood events and `set_mood`, mouth from speaker output level, blink/drift.
- `App/FaceHomeView.swift`, `App/ContentView.swift`: the face is now the main screen (full screen black). Tap opens the chat view (old PipelineView) as an overlay with a button back; metrics overlay is hidden on the face.
- Harness: `set_mood`, `show_chat`, `face_snapshot` (corner pixels + eye luminance), `fps` (Canvas-closure render rate, p95, dropped %, allocs/frame vs empty-Canvas baseline via `malloc_logger`, heap growth, prefill/decode windows with `withLLM`), state section `face`.
- `VolocalTests/FaceRenderTests.swift` (sim): corners #000000, eye luminance, 8 moods render differently.

## Proof
- Root cause of the earlier crash: `VLAllocCount.c` read a `_Thread_local` from inside the malloc_logger hook; dyld allocates TLV storage with calloc on first access, which re-entered the hook and recursed until stack overflow. The scope flag now lives in pthread TSD (key created before the hook is installed), which never allocates.
- Simulator: FaceRenderTests + UIRegistryCompletenessTests pass (`F04-sim-render-montage.png`).
- iPhone 13 Pro Max, Perf build, `validation/f04.sh`: PASS, 190 s (log `build/evidence/validation-runs/f04.log`, JSON in this directory).
  - Face on screen, set_mood happy / angry renders: `F04-neutral.png`, `F04-happy.png`, `F04-angry.png` (viewed; angry is red with lowered brows, chat hidden).
  - fps idle (`10-fps-idle.json`): 60.06 Hz, p95 16.8 ms, 29 allocs/frame (baseline 0), heap growth 0 KB.
  - fps speaking (`12-fps-tts.json`): 59.80 Hz, p95 16.77 ms, 29 allocs/frame, heap growth 721 KB (<= 1024).
  - fps during LLM (`13-fps-llm.json`): prefill 59.86 Hz / p95 16.83 ms, decode 60.00 Hz / p95 17.76 ms, 31.8 allocs/frame (baseline 0).
- After this run `validation/f04.sh` was changed once more, only to pull the three PNGs from the device outbox (the earlier `cp` never found them); the fingerprint is therefore stale and the reviewer's run records the pass.
- Open dependencies: F04.1 (F06), F04.2 (F03) in docs/ai/gaps.md.
