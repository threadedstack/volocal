#!/usr/bin/env bash
# On-device verification harness (Mac side). See Volocal/Debug/Harness.swift.
#
#   scripts/device.sh build                 # xcodegen + xcodebuild for the iPhone
#   scripts/device.sh install               # install the built app
#   scripts/device.sh launch [args...]      # (re)launch, optional launch arguments
#   scripts/device.sh deploy [args...]      # build + install + launch
#   scripts/device.sh terminate
#   scripts/device.sh cmd <name> ['{json args}'] [timeout]   # run a harness command, print result JSON
#   scripts/device.sh state                 # harness `state` dump
#   scripts/device.sh shot <name>           # screenshot -> build/evidence/<name>.png
#   scripts/device.sh logs [name] [since]   # app logs -> build/evidence/<name>.log
#   scripts/device.sh pull <remote> <local> # copy a file out of the app container
#   scripts/device.sh test [-only-testing:...] # run XCTest on the device
set -euo pipefail

DEVICE="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
BUNDLE="com.threadedstack.volocal"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/DerivedData"
EVIDENCE="$ROOT/build/evidence"
TMP="$ROOT/build/harness-tmp"
mkdir -p "$EVIDENCE" "$TMP" "$ROOT/build/logs"

dctl() { xcrun devicectl "$@" --quiet 2>&1; }

copy_to() {   # local remote
  xcrun devicectl device copy to --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$1" --destination "$2" --quiet >/dev/null 2>&1
}
copy_from() { # remote local
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$1" --destination "$2" --quiet >/dev/null 2>&1
}

build() {
  (cd "$ROOT" && xcodegen generate --quiet)
  local log="$ROOT/build/logs/build.log"
  if xcodebuild -project "$ROOT/Volocal.xcodeproj" -scheme Volocal \
      -destination "id=$DEVICE" -derivedDataPath "$DERIVED" -allowProvisioningUpdates build >"$log" 2>&1; then
    echo "BUILD SUCCEEDED"
  else
    grep -E "error:|BUILD FAILED" "$log" | head -40
    echo "BUILD FAILED (full log: $log)"; exit 1
  fi
}

install() {
  xcrun devicectl device install app --device "$DEVICE" "$DERIVED/Build/Products/Debug-iphoneos/Volocal.app" --quiet >/dev/null 2>&1 \
    && echo "INSTALLED" || { echo "INSTALL FAILED"; exit 1; }
}

launch() {
  xcrun devicectl device process launch --device "$DEVICE" --terminate-existing "$BUNDLE" "$@" --quiet >/dev/null 2>&1 \
    && echo "LAUNCHED" || { echo "LAUNCH FAILED"; exit 1; }
}

terminate() {
  local pid
  pid=$(xcrun devicectl device info processes --device "$DEVICE" 2>/dev/null | awk '/Volocal.app\/Volocal/ {print $1; exit}')
  [ -n "${pid:-}" ] && xcrun devicectl device process terminate --device "$DEVICE" --pid "$pid" --quiet >/dev/null 2>&1 || true
  echo "TERMINATED"
}

cmd() {
  local name="$1" args="${2:-}" timeout="${3:-30}"
  [ -z "$args" ] && args='{}'
  local id="c$(date +%s)$RANDOM"
  local f="$TMP/$id.json"
  printf '{"id":"%s","cmd":"%s","args":%s}' "$id" "$name" "$args" > "$f"
  copy_to "$f" "Documents/harness/inbox/$id.json" || { echo '{"ok":false,"error":"copy to device failed (app not running or harness off?)"}'; return 1; }
  local deadline=$((SECONDS + timeout + 5))
  while [ $SECONDS -lt $deadline ]; do
    if copy_from "Documents/harness/outbox/$id.json" "$TMP/$id.out.json" && [ -s "$TMP/$id.out.json" ]; then
      cat "$TMP/$id.out.json"; echo
      grep -q '"ok" : true' "$TMP/$id.out.json" && return 0 || return 1
    fi
    sleep 0.5
  done
  echo "{\"ok\":false,\"error\":\"timeout waiting for result of $name\"}"; return 1
}

shot() {
  local name="${1:-shot}"
  cmd screenshot "{\"name\":\"$name\"}" >/dev/null
  copy_from "Documents/harness/outbox/$name.png" "$EVIDENCE/$name.png" && echo "$EVIDENCE/$name.png"
}

logs() {
  local name="${1:-app}" since="${2:-}"
  local a="{\"name\":\"$name\"}"
  [ -n "$since" ] && a="{\"name\":\"$name\",\"since\":$since}"
  cmd logs "$a" 60 >/dev/null
  copy_from "Documents/harness/outbox/$name.log" "$EVIDENCE/$name.log" && echo "$EVIDENCE/$name.log"
}

runtests() {
  (cd "$ROOT" && xcodegen generate --quiet)
  local log="$ROOT/build/logs/test.log"
  set +e
  xcodebuild -project "$ROOT/Volocal.xcodeproj" -scheme Volocal -destination "id=$DEVICE" \
    -derivedDataPath "$DERIVED" -allowProvisioningUpdates "$@" test >"$log" 2>&1
  local rc=$?
  set -e
  grep -E "Test Case .*(passed|failed)|error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)|✔|✘|Test run with" "$log" | tail -80
  return $rc
}

sub="${1:-}"; shift || true
case "$sub" in
  build) build ;;
  install) install ;;
  launch) launch "$@" ;;
  deploy) build; install; launch "$@" ;;
  terminate) terminate ;;
  cmd) cmd "$@" ;;
  state) cmd state ;;
  shot) shot "$@" ;;
  logs) logs "$@" ;;
  pull) copy_from "$1" "$2" && echo "$2" ;;
  test) runtests "$@" ;;
  *) sed -n 2,15p "$0"; exit 1 ;;
esac
