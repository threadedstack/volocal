# G1 #30 - Bluetooth HFP route: NOT proven (row stays open)

Code added: `.allowBluetooth` in the production category (`SharedAudioEngine.sessionOptions`), `routeSnapshot`, `preferInput`, harness `audio_route`, unit test `testSessionOptionsAllowBluetoothHFP`.
Device run (`scripts/device.sh cmd audio_route`, `G1-30-route-probe.json`): the iPhone reports `allowsBluetooth:true` but `availableInputs` contains only `iPhone Microphone`. No Bluetooth headset is paired/connected, and the Mac has none either (`system_profiler SPBluetoothDataType`: only a Magic Trackpad). A real 16 kHz HFP route change therefore could not be exercised. No evidence was faked.
Unblock: connect a Bluetooth headset to the iPhone, then run `cmd audio_route '{"prefer":"bluetoothHFP"}'` and check `after.inputNodeRate` = 16000, `recovery` restarts, `drops` = 0.

## Update (re-attempt)
- `testSessionOptionsAllowBluetoothHFP` run on the iPhone 13 Pro Max: PASSED (`G1-30-unit-test.txt`).
- Re-checked hardware: `xcrun devicectl list devices` shows only the iPhone; `system_profiler SPBluetoothDataType` on the Mac shows only a not-connected Magic Trackpad; the app rebuilt and redeployed, `audio_route` still has no Bluetooth input to prefer. No Bluetooth headset exists in reach and a Mac cannot act as an HFP headset, so the 16 kHz route-change proof (inputNodeRate=16000, recovery restart, drops=0) cannot be produced. Row stays open; nothing simulated.
