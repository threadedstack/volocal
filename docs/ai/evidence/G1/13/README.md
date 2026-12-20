# G1 #13: a failed Keychain read is surfaced to the user, not treated as an empty API key

## What was done
- Earlier commit a3c06a0: `Keychain.get` throws on any status other than errSecItemNotFound. `SettingsStore` records `keychainReadError`, logs an error and reports `apiKeyError` in `json()`. It never overwrites the stored secret.
- This commit (fixes the verifier's rejection that the error was only in logs and the harness):
  - `SettingsStore.keychainReadError` is now `@Published`. New `remoteKeyUnavailable` is true while the key is unknown, for the remote provider to gate on.
  - `App/ContentView.swift`: a red `KeychainErrorBanner` ("The remote API key could not be read from the Keychain. Remote LLM requests are unavailable until the key is re-entered. Local AI is unaffected.") is shown in the app whenever the read failed.
  - `Keychain.app` (DEBUG only): launch argument `-VolocalKeychainFail 1` names an un-entitled access group so the app's real Keychain read fails with a real Security status. It never touches the stored secret.
  - Unit test extended to assert `remoteKeyUnavailable`.
  - The remote provider (R03) and Settings > Remote (S04) do not exist yet, so gating the send and the field-side message are recorded as ledger row 34 (DEPENDENCY on R03).

## Commands and results (iPhone 13 Pro Max)
- `scripts/device.sh deploy -VolocalKeychainFail 1`, wait for boot, then:
  - `cmd get_settings`: `"apiKeyError" : "keychain read failed: status(-34018)"`, `apiKeySet false` (`G1-13-fail-get-settings.json`).
  - Log: `[settings] keychain read failed: status(-34018) (API key unknown, not treated as empty)` (`G1-13-fail-logs.log`).
  - Screenshot `G1-13-fail-app.png`: the red banner is visible in the running app; the mic button and layout are intact.
- Normal relaunch: `apiKeyError : null`, no banner (`G1-13-healthy-app.png`, `G1-13-healthy-get-settings.json`).
- `scripts/device.sh test -only-testing:VolocalTests/SettingsStoreTests`: 21 tests, 0 failures, TEST SUCCEEDED (`G1-13-tests.log`).

## Why this proves the row
A failed read is distinguishable from an absent key, is shown to the user in the app, and is proven in the running app on the device with a real Security failure (-34018), alongside the healthy control. Remote-send gating is tracked by row 34 because no remote provider exists yet.
