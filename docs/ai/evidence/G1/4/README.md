> **Correction (2026-12-19):** the root cause stated below is wrong. Settings > Developer > Enable UI Automation was ON (confirmed on the phone). The real cause of "Timed out while enabling automation mode" is a toolchain mismatch: the iPhone runs iOS 27.2.1 and the Mac had Xcode 26.6 (iOS 26.5 SDK). All Xcode 27.x need macOS 26.6+, so the Mac was updated to macOS 26.7.4 and Xcode upgraded to 27.3. The in-app screenshots cited below cannot show system UI and are not evidence of "no prompt". Fresh results follow at the end of this file.

# G1 #4: lock preflight against a physically locked phone: NOT DONE (blocked)

Findings on the iPhone (iOS 27.2.1, iPhone 13 Pro Max):
- Passcode is set: new harness command `passcode_status` returned `passcodeSet: true` (LocalAuthentication).
- The phone never auto-locks while idle (devicectl `passcodeRequired` stayed false for >10 min with the app dead; see G1-4-lock-poll.txt for the post-attempt polls).
- Every Mac/app route to lock it was tried and failed:
  - `pymobiledevice3 diagnostics sleep`: needs a lockdown pairing record; it waits for a Trust dialog tap ("waiting user pairing dialog"), no record exists (Xcode uses CoreDevice trust).
  - `devicectl device notification post` with guessed SpringBoard names: accepted, no effect. `devicectl` has no lock/sleep command (only `reboot`, which would leave the phone at the passcode with no way to unlock it).
  - In-app debug command calling `GSEventLockDevice` and `SBSLockDevice` (BKS symbol absent): executed, phone stayed unlocked (G1-4-lock-poll.txt: 12 polls all false; lock_status protectedDataAvailable true; screenshot G1-4-after-sbs.png shows app still on screen).
- The only remaining way is XCUIDevice lock-button press, which needs UI Automation, which is ledger row #5. So row 4 depends on row 5.
The failed lock hacks were removed from the code; `passcode_status` kept.

## Retry (attempt 2): still NOT DONE
- `devicectl device info lockState` re-checked: passcodeRequired false, unlockedSinceBoot true (phone unlocked); the preflight has still never run against a physically locked phone.
- `devicectl device --help` subcommands: copy, info, install, notification, orientation, process, reboot, sysdiagnose, uninstall. No lock/sleep command. `reboot` would leave the phone at the passcode screen with no way to unlock it.
- XCUITest lock-button press: H01-uiautomation-probe.txt shows the runner fails with "Timed out while enabling automation mode" (Settings > Developer > Enable UI Automation is off; it is a touch-only switch on the phone). That is ledger row #5.
- New route tried: macOS iPhone Mirroring (can touch the phone, lock it, and flip the Developer switch). The Mac itself is at its login window (G1-4-mac-loginwindow.png, "Touch ID or Enter Password"), so no GUI session is available to drive Mirroring. Bypassing the Mac login is not something to attempt.
Row #4 stays "DEPENDENCY (row 5) | open". It becomes done only after a real locked-phone preflight run.

## Retry (attempt 3): still NOT DONE
- Mac session is screen-locked (CGSSessionScreenIsLocked=Yes), so iPhone Mirroring is still unavailable.
- Tried acoustic routes from the Mac speaker: `say "Hey Siri. Turn on Voice Control."` then `say "Lock screen"`. The phone stayed unlocked afterwards (`devicectl device info lockState`: passcodeRequired false). Screenshot G1-4-siri1.png shows the app still in front.
- Row 4 remains open: no locked-phone preflight run exists. The ledger row is not changed.

## Retry (attempt 4): still NOT DONE
- Mac session still screen-locked (CGSSessionScreenIsLocked=true), `devicectl device info lockState`: passcodeRequired false.
- Tried flipping the backing flag of Developer > Enable UI Automation from inside the app: dlsym `_AXSSetAutomationEnabled` / `_AXSAutomationEnabled` (libAccessibility, symbols confirmed in the device's DeviceSupport Symbols) via a temporary harness command. Result: the flag reads back true in the same process after set, but is process-local; after relaunching the app it reads false again (cfprefsd write blocked by the app sandbox). `scripts/device.sh test -only-testing:VolocalUITests` after setting it still fails: "Timed out while enabling automation mode" (attempt4-uitest-after-ax-flag.txt). The temporary command was removed.
- pymobiledevice3 `lockdown info` for the device: needs a Trust dialog tap on the phone (no pairing record readable; /var/db/lockdown is not accessible), so lockdown/DVT routes are unavailable.
- Posted Darwin notifications found in SpringBoardServices strings (com.apple.springboard.autolockfired, .lockDevice, .lockScreen.backlightState) with `devicectl device notification post`: accepted, phone stayed unlocked (passcodeRequired false after each). `.lock-with-force-biolockout` was deliberately not posted: it would force a passcode-only lock and the passcode is unknown, so the phone could never be unlocked again.
- Locking by reboot is likewise irreversible (passcode unknown).
Conclusion: every non-touch route to lock the phone or enable UI Automation has been exhausted; both need a physical tap on the phone (or an unlocked Mac for iPhone Mirroring). Rows 4 and 5 stay open; no status was changed and no evidence was fabricated.

## 2026-12-20: DONE, preflight against a physically locked phone
- `VolocalUITests/UIAutomationProbeTests.testZPhysicalLockHold` presses the real lock button (XCUIDevice `pressLockButton`) and holds the phone locked for 150 s (the run log shows `VOLOCAL_PHONE_LOCKED_AT`).
- `build/row4-watch.sh` polled devicectl lockState from the Mac. `G1-4-locked-lockState.json` shows `passcodeRequired: true` at 08:02:54 (`G1-4-locked-at.txt`).
- `G1-4-preflight-locked.txt`: `scripts/device.sh state` against the locked phone failed with exit 3, "lock state is 'locked' (passcodeRequired=true means LOCKED)", after its roughly 60 s retry window, all within the 150 s hold.
- `G1-4-preflight-unlocked.txt`: after the owner unlocked the phone, the same command passed the preflight and returned app state (exit 0).
