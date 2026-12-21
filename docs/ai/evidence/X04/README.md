# X04 ThermalGovernor evidence

No evidence files are committed yet: the previous lane evidence was measured on a stand-in face and an older build, so it was removed rather than left to be read against the final code. `validation/x04.sh` (run by the reviewer on the iPhone, Perf build, `CONFIG=Perf scripts/device.sh deploy`) writes, into this directory:

- `X04-system.json` (real thermal state followed with no forcing), `X04-policy.json` (policy per state; `nctxChanged:false` everywhere)
- `X04-fps.json` (`thermal_fps` on the real `RobotFaceView`: measured Canvas Hz per state/activity, glow policy, `config:"Perf"`)
- `X04-glow-*.png`, `X04-glow-pixels.txt` (halo pixels full > simplified > off on the real face)
- `X04-serious.png`, `X04-critical.png` (the "Cooling N fps" chip on the real face screen), `X04-panel-brightness.json` (IORegistry backlight readback)
- `X04-state-idle-listening.json` (VAD gate duty cycle < 25%), `X04-gate-speech.json` (real speech through the gate), `X04-thermal.log`, `X04-final.json`, `X04-stale-recovered.json/.png`, `X04-dimmed-before-kill.png`

Unit tests: `ThermalGovernorTests` (`// target: sim`), including `testRealFaceRendererFollowsTheGlowPolicy`. Ledger: `docs/ai/gaps.md` rows X04.1-X04.7 (X04.3 is the X02-owned soak DEPENDENCY).
