# F06 evidence

Run: `scripts/validate-changed.sh f06` on the iPhone 13 Pro Max (Debug build, 516 s, PASS, 14 checks); log `build/evidence/validation-runs/f06.log`.

- `01-state-face.json`, `F06-face.png`: after load the root is the bare face (`ui.screen=face`, drawer/transcript/metrics off, `idleTimerDisabled=true`). The orange dot at top right is the thermal indicator: the phone was at thermal `Serious` during the run (see `metrics.thermal` in the state file); the check asserts the dot appears exactly when route != ok or thermal is Serious/Critical.
- `F06-fallback.png`, `03-state-fallback.json`: `set_route_status fallback` shows the yellow dot, chip "Fallback: local".
- `F06-drawer.png`, `04-state-drawer.json`: tap (`face.toggleDrawer`) opens the drawer: mic, chip "Local", Transcript, Metrics, Reset chat, Settings. Toggles and Settings sheet: `05-*`, `06-*`; second tap closes: `07-*`.
- `F06-transcript.png`: transcript overlay (off by default, enabled from the drawer) over the face during a real streamed turn, below the mouth.
- `10-*`, `ui-log.txt`: Preferences then Volocal: backgroundCount 0->1, foregroundCount 0->1, log order `scene background`, `keepAwake=off`, `scene active`, `keepAwake=on`.
- `11-*`, `F06-after-wait.png`: after 330 s idle (Auto-Lock worst case 5 min + 30 s): `lockstate` unlocked, `ping` answers, `isIdleTimerDisabled=true`, app active.

Flicker fix: the streaming bubble was rebuilt with a new UUID per token and scrolled with animation; it now has a fixed id, no animation, and text from `TranscriptModel` (<= 10 Hz, subscribed only while visible). Proven by `FaceHomeTests.testStreamedTokensAreCoalescedToTenHz` (Simulator).
Simulator tests: `scripts/test-changed.sh --sim` (FaceHomeTests, UIRegistryCompletenessTests and the other stale sim suites), all passing.
