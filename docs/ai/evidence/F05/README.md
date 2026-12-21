# F05 evidence

Builder run (Simulator only; the iPhone proof is the reviewer's single run of `validation/f05.sh`, per the task rules):

- `scripts/test-changed.sh --sim`: ExtrasTests (4 tests, all pass) plus the other stale sim suites, 210 tests, 0 failures.
  ExtrasTests asserts slot counts never exceed capacity and are 0 when an extra is off, moods without extras draw none,
  and each of the 8 extras (tears, hearts, blush, sweat, Zzz, question, anger mark, sparkles) changes pixels inside its
  region against the identical frame with that extra forced to 0.
- `extras-sim-render.png`: contact sheet rendered by `ExtrasTests` through the real `FaceShapes.draw` (sparkles/amazed,
  anger/angry, question/confused, blush+hearts/love, hearts/love, tears/sad, sweat/scared, Zzz/sleepy). Looked at: every extra is visible.

Reviewer iPhone proof (`validation/f05.sh`, deploys Perf): for sad, love, scared, sleepy, confused, angry, embarrassed, amazed
it sets the mood (intensity 3), waits 1.2 s, asserts `state.face.extras.<name> > 0`, runs `extras_diff` (freezes the face clock,
captures extras-on and the same frame with extras forced to 0, asserts region RMSE > 0.01) and pulls `F05-<mood>.png`; then
`fps` (8 s) for love and sleepy asserting renderHz >= 55, p95 <= 20 ms, allocs/frame <= baseline + 50, heap growth <= 1 MB.

Environment note: at the time of the builder's attempt the iPhone app container had no models (`models.* = notDownloaded`,
Documents/models empty, wiped by another agent at 03:24), so `wait_ready` timed out and the device run was not completed;
the lock script then refused the phone to builders. Before the reviewer run, `cmd download_models` must finish (`wait_ready`).
No device pass is recorded for f05.
