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
