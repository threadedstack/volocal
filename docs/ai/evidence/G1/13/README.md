# G1 #13: a failed Keychain read is no longer an empty API key

## What was done
- `Volocal/App/Keychain.swift`: `get(account:)` now `throws`. It returns nil only for `errSecItemNotFound`. Any other Security status (or undecodable data) throws `KeychainError.status`. Added an optional `accessGroup` (nil in production) so a test can force a real Security failure.
- `Volocal/App/SettingsStore.swift`: the load-time read catches the error and records `keychainReadError`. It logs an error ("API key unknown, not treated as empty"), and `json()` reports `apiKeyError` (a string, or null when healthy). The failed read never deletes or overwrites the stored secret. A successful later write clears the error.
- `VolocalTests/SettingsStoreTests.swift`: new `testFailedKeychainReadSurfacesAnError`. Existing tests were updated for the throwing API.

## Commands and results (iPhone 13 Pro Max)
- `scripts/device.sh test -only-testing:VolocalTests/SettingsStoreTests`: 21 tests, 0 failures, TEST SUCCEEDED (`G1-13-tests.log`). The new test stores a key, reads it with an un-entitled access group, and gets a real non-NotFound OSStatus thrown. A missing item still returns nil. The store built on the failing keychain has `keychainReadError` set, `apiKeySet=false` and `apiKeyError` as a string. A healthy store has no error and sees the key. The stored secret is still intact afterwards.
- `scripts/device.sh deploy` then `cmd get_settings`: `"apiKeyError" : null`, `"apiKeySet" : false` on the healthy real keychain (`G1-13-get-settings.json`). Screenshot `G1-13-app.png` shows the app fully booted ("Tap to start").

## Why this proves the row
A failed read is now distinguishable from an absent key at the Keychain API, the error is surfaced in the log and in the harness/settings state, and this is proven on the device with a real Security failure, not a mock.
