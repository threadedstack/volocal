# A06 SettingsStore evidence

Implemented: `App/SettingsStore.swift` (document, store, migration hook, validation, sentinel), `App/Keychain.swift`; wiring in `VolocalApp` (apply persisted model ctx/sampling/voice before `configure`, loading sentinel around it); harness `set_setting`, `get_settings`, `settings_sentinel`, state section `settings`; `set_sampling`/`set_context_params` now persist per model.

## Unit tests (on the iPhone 13 Pro Max)
`scripts/device.sh test -only-testing:VolocalTests/SettingsStoreTests`: 15/15 pass (`A06-settingsstore-tests.log`). Covers roundtrip, v0 migration, v1 missing fields, future version, corrupt file, per-section recovery, API key not in file (Keychain only), validation, sentinel stale counting, immediate persistence.
Full suite `scripts/device.sh test`: 203 tests, 0 failures (`A06-fulltest-summary.txt`). xcodebuild still reports TEST FAILED only because the separate VolocalUITests runner cannot enable automation mode (environment limitation, same as A05; unrelated).

## On-device validation
1. `deploy`; `cmd set_setting '{"key":"face.accentHex","value":"#FF8800"}'`; also set `llm.remote.apiKey` and `set_sampling temperature 0.33`.
2. Invalid value `"orange"` rejected: `A06-set-bad.json` (`ok:false`, "bad value ... #RRGGBB").
3. `terminate`; `launch`; `get_settings`: `A06-get-after-relaunch.json` shows `face.accentHex=#FF8800`, `apiKeySet=true`, `loadedVersion=1`, `samplingByModelID` holding temperature 0.33; `get_sampling` after relaunch reports 0.33 (applied by `settings.apply` at launch).
4. `pull "Library/Application Support/settings.json"`: `A06-settings.json`. `grep -ci apikey` = 0 and the secret string count = 0; the key lives only in the Keychain.
5. Log `[settings] loaded v=1 migratedFrom=none ... apiKeySet=true` and `[settings] applied ... sampling=true` in `A06-relaunch-logs.txt` (pulled from the file sink, relaunch-safe).
6. Extra (D06 plumbing): `settings_sentinel begin`, terminate, relaunch: `A06-sentinel-stale.json` has `staleSentinelAtLaunch {staleLaunches:1}`; log `[settings] stale loading sentinel ... staleLaunches=1`; the load then clears it (`sentinel cleared`).
7. Screenshot `A06-app.png`: app boots and is ready after the relaunches. Test values were reset afterwards (accent #4FC3F7, no key, default sampling).

## Deviations
- Schema is version 1 (matching the plan's `loaded v=1` log). "Migration from v1" is therefore implemented as a migration chain with a real v0 (pre-versioned flat-key) -> v1 step, tested, plus lenient decoding so v1 files missing newer fields keep their values; future-version files are read best-effort.
- Settings file path is `Library/Application Support/settings.json` (container-relative), not under `Documents/..`.
- `RemoteServerConfig.apiKey` stays in the struct (spec 4A shape) but is excluded from Codable and synced to the Keychain.
- Added `audio`/`debug` sections for the `audio.preferredIOBufferMs`, `debug.moodPrefill`, `debug.sleepScale` keys required by R3.

## Review fixes
Re-validated on the iPhone: SettingsStoreTests 20/20 (`A06-settingsstore-tests.log`), full suite summary in `A06-fulltest-summary.txt`; on device `set_setting voice.speed 1` accepted, `face.transcript 3` rejected (`A06-set-bad-bool.json`), accent/sampling persisted across terminate+launch (`A06-get-after-relaunch.json`), no apiKey in `A06-settings.json`.

| # | Finding | Verdict | Resolution |
|---|---|---|---|
| 1 | `set_setting` rejects numbers 0/1 (`value is Bool`) | Real (major) | `CFGetTypeID == CFBooleanGetTypeID` distinguishes real bools; `bool()` no longer accepts 0/1 numbers. Test `testNumbersZeroAndOneAreNumbersNotBools`. |
| 2 | All-or-nothing decode of per-model params | Real (major) | `ContextInitParams` has a lenient `init(from:)`; per-model dictionaries decode entry by entry (`LenientDictionary`), dropping only a bad entry. Test `testBadPerModelEntryDropsOnlyThatEntry`. |
| 3 | Sentinel and apply used different model ids | Real (major) | `VolocalApp` resolves one `modelID` (activeModelID, else registry filename) for `apply`, `beginLoading` and the harness persistence. |
| 4 | Failed read treated as no file | Real (minor) | Only no-such-file counts as absent; other read errors run on in-memory defaults and disable saving. Test `testUnreadableFileIsNotOverwritten`. Keychain read failure shape left as is (no API to distinguish cheaply). |
| 5 | Saving over a newer-schema file drops data | Real (minor) | The file is copied to `settings.v<N>.json` once before the first overwrite. Test `testSavingOverFutureVersionBacksItUp`. |
| 6 | Persisted ctx params not normalized | Real (minor) | Normalized on decode and in `apply`. Test `testPersistedContextParamsAreNormalized`. |
| 7 | Plan coverage / unconsumed keys | Acknowledged | `voice.speed`, `eouDebounceMs`, `activePersonaID`, `templateOverrideID`, `face.*` (except accent), `audio.*`, `debug.*` are persistence-only until their consumer items (S/P/D items). The sentinel brackets the whole `configure` (STT+TTS+LLM) and is labelled with the LLM id; `endLoading` after a failed (non-crashing) load is kept deliberately so a clean failure does not count as a crash. v1->v2 migration test lands with the first v2 field. |
