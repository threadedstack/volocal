# S01 evidence

Status: implemented; builder runs were Simulator only. The iPhone proof is `validation/s01.sh` (run by the reviewer with
`scripts/validate-changed.sh s01`), which writes its state JSON and the six screenshots (`S01-brain/persona/remote/voice/face`,
`S01-closed`) plus `S01-ui_tree.json` into this directory. None of those files exist yet because that run has not happened.

Simulator runs (iPhone 17 Pro Max simulator, `scripts/test-changed.sh --sim`):
- `SettingsShellTests` (3 tests) and `UIRegistryCompletenessTests` (now also hosts `SettingsRootView`, so `settings.done` and
  `settings.tab.*` are checked against the manifest both ways): pass.
- `VolocalUITests/SmokeUITests` (real touch via XCUITest in the Simulator, app launched with `-VolocalUIFace`): tap face, tap
  drawer Settings, switch Remote/Voice/Face/Brain, open the Persona tab (embedded persona list), Done closes: pass.
  `sim-settings-persona.png` and `sim-settings-voice.png` are screenshots from that run.
- XCUITest is not run on the iPhone (needs a passcode); per plan R2 it is best-effort there.

Scope notes: the Brain/Remote/Voice/Face tabs show a short description until S02/S04/S05/S06 add their screens. The Persona tab
hosts the P01 persona list (S03 still owns validating it in the drawer, gaps row 36). The drawer Settings button now opens this shell
(gaps row F06.2); `validation/f06.sh` uses `close_settings`.
