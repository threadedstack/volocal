#!/bin/bash
# Run VolocalUITests on the iPhone (iOS 27) with the installed Xcode 26.6 toolchain.
#
# Xcode 26.6 embeds iOS 26 XCTest frameworks in the UI test runner; against iOS 27 they time out
# with "Timed out while enabling automation mode". Xcode 27.3 (unpacked in ~/Applications, license
# not accepted system-wide, so xcodebuild can't use it directly) supplies the iOS 27 frameworks:
# build-for-testing with 26.6, swap the runner's XCTest frameworks for 27.3's, re-sign, then
# test-without-building. The runner keeps its arm64 executable (27.3's XCTRunner is arm64e only and
# can't load the arm64 test bundle).
#
# iOS 27 then asks the phone owner to authenticate (Face ID / passcode) to enable automation mode;
# the phone must be unlocked and someone must approve that prompt.
#
# Usage: scripts/uitest.sh [extra xcodebuild args, e.g. -only-testing:VolocalUITests/SmokeTests]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
X27="${XCODE27:-$HOME/Applications/Xcode-27.3.app}/Contents/Developer/Platforms/iPhoneOS.platform/Developer"
DD="$ROOT/build/DD-uitest"
PROD="$DD/Build/Products/Debug-iphoneos"
RUNNER="$PROD/VolocalUITests-Runner.app"
ID="${VOLOCAL_SIGN_ID:-Apple Development: Lance Tipton (86K8WQZ3Y3)}"
mkdir -p "$ROOT/build/logs"

"$ROOT/scripts/device-lock.sh" check || exit 1
[ -d "$X27" ] || { echo "missing Xcode 27.3 platform at $X27" >&2; exit 1; }

xcodebuild -project "$ROOT/Volocal.xcodeproj" -scheme Volocal -destination "generic/platform=iOS" \
  -derivedDataPath "$DD" -allowProvisioningUpdates build-for-testing > "$ROOT/build/logs/uitest-build.log" 2>&1 \
  || { tail -20 "$ROOT/build/logs/uitest-build.log"; exit 1; }

ENT="$(mktemp)"
codesign -d --entitlements - --xml "$RUNNER" > "$ENT"
for f in XCTest XCUIAutomation Testing; do
  rm -rf "$RUNNER/Frameworks/$f.framework"; cp -R "$X27/Library/Frameworks/$f.framework" "$RUNNER/Frameworks/"
done
for f in XCTAutomationSupport XCTestCore XCTestSupport; do
  rm -rf "$RUNNER/Frameworks/$f.framework"; cp -R "$X27/Library/PrivateFrameworks/$f.framework" "$RUNNER/Frameworks/"
done
cp "$X27/usr/lib/libXCTestSwiftSupport.dylib" "$RUNNER/Frameworks/"
for f in "$RUNNER"/Frameworks/*; do case "$f" in *.framework|*.dylib) codesign -f -s "$ID" "$f" >/dev/null 2>&1;; esac; done
codesign -f -s "$ID" "$RUNNER/PlugIns/VolocalUITests.xctest" >/dev/null 2>&1
codesign -f -s "$ID" --entitlements "$ENT" "$RUNNER" >/dev/null 2>&1
codesign --verify --deep --strict "$RUNNER"
rm -f "$ENT"

XCTESTRUN="$(ls "$DD"/Build/Products/*.xctestrun | head -1)"
RESULT="$DD/uitest-$(date +%Y%m%d-%H%M%S).xcresult"
set +e
xcodebuild test-without-building -xctestrun "$XCTESTRUN" -destination "id=$DEVICE" \
  -only-testing:VolocalUITests -resultBundlePath "$RESULT" "$@" > "$ROOT/build/logs/uitest.log" 2>&1
rc=$?
set -e
grep -E "Test Case|encountered an error|TEST .*(SUCCEEDED|FAILED)" "$ROOT/build/logs/uitest.log" | tail -30
echo "result bundle: $RESULT"
exit $rc
