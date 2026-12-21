# S03 Persona tab: evidence

## Built
- The persona screens (`Settings/PersonaListView.swift`, `PersonaEditorView.swift`) are now only reachable in the Settings drawer's Persona tab. The standalone persona sheet (`FaceHomeView` `.sheet`, `PersonaSheetState.isPresented`, the list's own Done button and `persona.done` control) is removed. Harness `open_persona{edit?}` opens Settings on the Persona tab (optionally straight into the editor); `close_persona` closes the drawer. Closing the drawer resets the editor so the tab reopens on the list.
- Editor: the default-model field is now a Picker over the catalog models (plus "Keep the active model" and a custom file name already stored) instead of a free text field; still driven by `ui_set_text persona.model`.
- `validation/s03.sh` (iPhone, reviewer run): drawer Persona tab, create with temperature 0.2 + gemma default model, duplicate / select / edit through the tab controls, temperature + model applied, editor save, 25% limit block (`persona.saveBlocked`, nothing written), Default reverts both, reset Default; shots S03-list, S03-editor, S03-editor-blocked.

## Proof so far (builder, Simulator only)
- `scripts/test-changed.sh --sim`: 256 tests, 0 failures (SettingsShellTests incl. the new editor-reset test, UIRegistryCompletenessTests with the regenerated control manifest). Recorded as Simulator passes.
- The Simulator cannot show the drawer (onboarding blocks it without models), so `validation/s03.sh` has not been run here; the iPhone run is the reviewer's single proof.
