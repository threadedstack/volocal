2026-12-22 device run of validation/v03.sh: camera permission is notDetermined on the iPhone; CameraPermissionUITest cannot run
(iOS 27 "Enter iPhone Passcode for 'XCTest'" sheet needs the owner; uitest.sh -> "Timed out while enabling automation mode").
devicectl simulate biometrics: "Device does not support any biometrics". Camera checks (fps, frames, orientation, aec with camera, bg/fg) did not run.
Passed: voice turn, mode-off stop. Logs: 01-permission.json, 10-front.json, uitest.log.
