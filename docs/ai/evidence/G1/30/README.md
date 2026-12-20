# G1 #30 - Bluetooth HFP route: NOT proven (row stays open)

Code added: `.allowBluetooth` in the production category (`SharedAudioEngine.sessionOptions`), `routeSnapshot`, `preferInput`, harness `audio_route`, unit test `testSessionOptionsAllowBluetoothHFP`.
Device run (`scripts/device.sh cmd audio_route`, `G1-30-route-probe.json`): the iPhone reports `allowsBluetooth:true` but `availableInputs` contains only `iPhone Microphone`. No Bluetooth headset is paired/connected, and the Mac has none either (`system_profiler SPBluetoothDataType`: only a Magic Trackpad). A real 16 kHz HFP route change therefore could not be exercised. No evidence was faked.
Unblock: connect a Bluetooth headset to the iPhone, then run `cmd audio_route '{"prefer":"bluetoothHFP"}'` and check `after.inputNodeRate` = 16000, `recovery` restarts, `drops` = 0.
