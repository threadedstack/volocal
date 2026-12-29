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
#   scripts/device.sh put <local> <remote>  # copy a file into the app container (e.g. Documents/x.aiff)
#   scripts/device.sh test [-only-testing:...] # run XCTest on the device (fails on 0 executed tests)
#   scripts/device.sh lockstate             # print locked/unlocked (devicectl device info lockState)
#   scripts/device.sh logpull [dir]         # pull Documents/harness/logs -> build/evidence/<dir>
#
# Environment: CONFIG=Perf (optimised Debug-flavoured build), VOLOCAL_DEVICE=<id>,
#              SKIP_LOCK_CHECK=1 (skip the locked-device preflight).
#              VOLOCAL_TARGET=sim: run every subcommand against this worktree's own iOS Simulator
#              ("Volocal-<worktree>", created on first use) instead of the iPhone. No device lock, no
#              lock preflight. Only for checks tagged `target: sim` (see scripts/checks.py).
# Every deploy|test|cmd|state|shot|logs first aborts if the device is locked (H01).
set -euo pipefail

DEVICE="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
BUNDLE="com.threadedstack.volocal"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${CONFIG:-Debug}"
DERIVED="$ROOT/build/DerivedData"
EVIDENCE="$ROOT/build/evidence"
TMP="$ROOT/build/harness-tmp"
mkdir -p "$EVIDENCE" "$TMP" "$ROOT/build/logs"

SIM=""
if [ "${VOLOCAL_TARGET:-device}" = "sim" ]; then
  DERIVED="$ROOT/build/DD-sim"
  SIM="$("$ROOT/scripts/sim.sh" udid)" || { echo "no simulator available (scripts/sim.sh udid failed)" >&2; exit 1; }
  sim_data() { xcrun simctl get_app_container "$SIM" "$BUNDLE" data 2>/dev/null; }
fi

dctl() { xcrun devicectl "$@" --quiet 2>&1; }

copy_to() {   # local remote  (devicectl occasionally fails transiently: retry)
  local n
  if [ -n "$SIM" ]; then local d; d="$(sim_data)" || return 1; mkdir -p "$d/$(dirname "$2")"; cp "$1" "$d/$2"; return; fi
  local err
  for n in 1 2 3; do
    err=$(xcrun devicectl device copy to --device "$DEVICE" --domain-type appDataContainer \
      --domain-identifier "$BUNDLE" --source "$1" --destination "$2" --quiet 2>&1) && return 0
    # The app's inbox pump consumes (deletes) a command file the moment it lands; devicectl then fails its
    # post-copy lookup of the destination ("Failed to retrieve the file node ... No such file"). The file was
    # delivered: a retry would only be deduped. A copy that really failed shows up as a result timeout in `cmd`.
    case "$err" in *"Failed to retrieve the file node for $2"*) return 0 ;; esac
    sleep 1
  done
  echo "devicectl copy to failed 3x: $(printf '%s' "$err" | tr '\n' ' ' | cut -c1-400)" >&2   # reason stays in the evidence
  return 1
}
copy_from() { # remote local
  if [ -n "$SIM" ]; then local d; d="$(sim_data)" || return 1; [ -e "$d/$1" ] || return 1; rm -rf "$2"; cp -R "$d/$1" "$2"; return; fi
  xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
    --domain-identifier "$BUNDLE" --source "$1" --destination "$2" --quiet >/dev/null 2>&1
}

# Prints "locked" or "unlocked" for a `devicectl device info lockState --json-output` file.
# passcodeRequired == true means the device is currently locked behind its passcode.
lock_verdict() {
  local v
  v=$(plutil -extract result.passcodeRequired raw -o - "$1" 2>/dev/null) || { echo "unknown"; return; }
  [ "$v" = "true" ] && echo locked || echo unlocked
}

# Aborts (exit 3) when the device is locked or unreachable. Retries for ~60 s on transient failures.
preflight() {
  [ "${SKIP_LOCK_CHECK:-0}" = "1" ] || [ -n "$SIM" ] && return 0
  local json="$TMP/lockstate.json" tries=0 verdict
  while :; do
    rm -f "$json"
    if xcrun devicectl device info lockState --device "$DEVICE" --json-output "$json" >/dev/null 2>&1 && [ -s "$json" ]; then
      verdict=$(lock_verdict "$json")
      [ "$verdict" = "unlocked" ] && return 0
      tries=$((tries + 1))
      [ $tries -ge 12 ] && { echo "ERROR: device $DEVICE lock state is '$verdict' (passcodeRequired=true means LOCKED). Unlock it; harness commands cannot run." >&2; exit 3; }
    else
      tries=$((tries + 1))
      [ $tries -ge 12 ] && { echo "ERROR: device $DEVICE unreachable (devicectl lockState failed). Check 'xcrun devicectl list devices'." >&2; exit 3; }
    fi
    sleep 5
  done
}

# Poll deadline (seconds) for a command: args.timeout / args.seconds / args.ms / args.sampleMs
# (+10 s margin), else the explicit third argument, else 30 s. (R3-19)
derive_timeout() {  # args-json explicit-or-empty
  local args="$1" explicit="$2" v
  for key in timeout seconds; do
    v=$(printf '%s' "$args" | grep -oE "\"$key\"[[:space:]]*:[[:space:]]*[0-9]+(\.[0-9]+)?" | head -1 | grep -oE "[0-9]+(\.[0-9]+)?$" || true)
    [ -n "$v" ] && { awk -v v="$v" 'BEGIN{printf "%d", v+10}'; return; }
  done
  for key in ms sampleMs; do
    v=$(printf '%s' "$args" | grep -oE "\"$key\"[[:space:]]*:[[:space:]]*[0-9]+(\.[0-9]+)?" | head -1 | grep -oE "[0-9]+(\.[0-9]+)?$" || true)
    [ -n "$v" ] && { awk -v v="$v" 'BEGIN{printf "%d", v/1000+10}'; return; }
  done
  echo "${explicit:-30}"
}

# What is installed on the target, shared by every worktree (they all install onto the one iPhone).
STAMP="$(cd "$ROOT" && cd "$(git rev-parse --git-common-dir)/.." && pwd)/build/installed-${SIM:-$DEVICE}.stamp"

build() {
  "$ROOT/scripts/llama-xcframework.sh" >/dev/null
  (cd "$ROOT" && xcodegen generate --quiet)
  local log="$ROOT/build/logs/build.log"
  local dest="generic/platform=iOS"; [ -n "$SIM" ] && dest="id=$SIM"
  if xcodebuild -project "$ROOT/Volocal.xcodeproj" -scheme Volocal \
      -configuration "$CONFIG" -destination "$dest" -derivedDataPath "$DERIVED" -allowProvisioningUpdates build >"$log" 2>&1; then
    echo "BUILD SUCCEEDED"
  else
    grep -E "error:|BUILD FAILED" "$log" | head -40
    echo "BUILD FAILED (full log: $log)"; exit 1
  fi
}

install() {
  if [ -n "$SIM" ]; then xcrun simctl install "$SIM" "$DERIVED/Build/Products/$CONFIG-iphonesimulator/Volocal.app" && echo "INSTALLED (simulator)" || { echo "INSTALL FAILED"; exit 1; }; return; fi
  xcrun devicectl device install app --device "$DEVICE" "$DERIVED/Build/Products/$CONFIG-iphoneos/Volocal.app" --quiet >/dev/null 2>&1 \
    && echo "INSTALLED" || { echo "INSTALL FAILED"; exit 1; }
}

launch() {
  if [ -n "$SIM" ]; then xcrun simctl launch --terminate-running-process "$SIM" "$BUNDLE" "$@" >/dev/null && echo "LAUNCHED (simulator)" || { echo "LAUNCH FAILED"; exit 1; }; return; fi
  xcrun devicectl device process launch --device "$DEVICE" --terminate-existing --quiet "$BUNDLE" -- "$@" >/dev/null 2>&1 \
    && echo "LAUNCHED" || { echo "LAUNCH FAILED"; exit 1; }
}

terminate() {
  if [ -n "$SIM" ]; then xcrun simctl terminate "$SIM" "$BUNDLE" >/dev/null 2>&1 || true; echo "TERMINATED"; return; fi
  local pid
  pid=$(xcrun devicectl device info processes --device "$DEVICE" 2>/dev/null | awk '/Volocal.app\/Volocal/ {print $1; exit}')
  [ -n "${pid:-}" ] && xcrun devicectl device process terminate --device "$DEVICE" --pid "$pid" --quiet >/dev/null 2>&1 || true
  echo "TERMINATED"
}

# True when the app process is alive. An XCTest run (test-changed.sh) ends the installed app, so a command sent
# afterwards is delivered to a dead process and only ever times out: ping then reads a stale status.json.
app_running() {
  if [ -n "$SIM" ]; then xcrun simctl spawn "$SIM" launchctl list 2>/dev/null | grep -q "UIKitApplication:$BUNDLE"; return; fi
  # `devicectl info processes` sometimes returns a truncated/failed listing: only a complete listing (it always
  # contains launchd) may say "not running", otherwise retry; an unreadable listing counts as running (never relaunch blindly).
  local out n
  for n in 1 2 3 4 5; do
    out=$(xcrun devicectl device info processes --device "$DEVICE" 2>/dev/null) || true
    case "$out" in *"/sbin/launchd"*)
      printf '%s' "$out" | grep -q 'Volocal.app/Volocal' && return 0
      [ "$n" -ge 2 ] && return 1 ;;   # two complete listings without the app
    esac
    sleep 1
  done
  return 0
}

# Relaunches the app when it is not running (after an XCTest run, a crash or a device reboot); no-op otherwise.
ensure_running() {
  if app_running; then echo "RUNNING"; else echo "app not running, relaunching" >&2; launch; fi
}

cmd() {
  local name="$1" args="${2:-}" timeout
  [ -z "$args" ] && args='{}'
  timeout=$(derive_timeout "$args" "${3:-}")
  local id="c$(date +%s)$RANDOM"
  local f="$TMP/$id.json"
  printf '{"id":"%s","cmd":"%s","args":%s}' "$id" "$name" "$args" > "$f"
  # devicectl can report a failed copy although the file arrived (seen: 'duplicate delivery ignored' in the app log),
  # so a failed copy never aborts here: the command id is deduplicated by the harness and the outbox poll decides.
  local copied=1
  copy_to "$f" "Documents/harness/inbox/$id.json" || copied=0
  local deadline=$((SECONDS + timeout + 5)) alive=$((SECONDS + 15))
  # timeline_turn, bg_wait, fps (with the model) and the spoken-turn commands (ctx_matrix, bg_turn, ckpt_turn) carry their own stall detection inside the app (their timeout is a stall allowance, not a total): past the
  # nominal deadline this keeps waiting for their result while the app runs and its main thread answers.
  local selfbound=0 blocked=0; case "$name" in timeline_turn|bg_wait|fps|ctx_matrix|bg_turn|ckpt_turn) [ $copied = 1 ] && selfbound=1 ;; esac
  while [ $SECONDS -lt $deadline ] || { [ $selfbound = 1 ] && [ $blocked -lt 4 ]; }; do
    # Past the deadline: the wait ends when the app dies or its main thread stays blocked over four looks in a row (one hitch is not a stall).
    if [ $SECONDS -ge $deadline ]; then
      if copy_from "Documents/harness/status.json" "$TMP/status.json" && grep -q '"mainBlocked" *: *true' "$TMP/status.json"; then blocked=$((blocked + 1)); else blocked=0; fi
    fi
    # The app died (a crash): no result will come, so the command fails now instead of at its timeout.
    if [ $SECONDS -ge $alive ]; then alive=$((SECONDS + 15)); app_running || break; fi
    if copy_from "Documents/harness/outbox/$id.json" "$TMP/$id.out.json" && [ -s "$TMP/$id.out.json" ]; then
      cat "$TMP/$id.out.json"; echo
      grep -q '"ok" : true' "$TMP/$id.out.json" || return 1
      return 0
    fi
    sleep 0.5
  done
  # Diagnose: the off-main inbox pump publishes status.json (mainBlocked / queued ids).
  local diag=""
  if copy_from "Documents/harness/status.json" "$TMP/status.json" && [ -s "$TMP/status.json" ]; then
    diag=$(tr -d '\n ' < "$TMP/status.json")
  fi
  [ $copied -eq 0 ] && { echo '{"ok":false,"error":"copy to device failed and no result arrived (app not running or harness off?)"}'; return 1; }
  if ! app_running; then
    echo "{\"ok\":false,\"error\":\"app process is not running (an XCTest run or a crash ended it; the status.json is stale): run scripts/device.sh ensure\",\"appRunning\":false,\"command\":\"$name\"}"; return 1
  fi
  echo "{\"ok\":false,\"error\":\"timeout waiting for result of $name\",\"harnessStatus\":${diag:-null}}"; return 1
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
  rm -f "$STAMP"   # the test run installs its own build over the app
  if [ "${SKIP_LINT:-0}" != 1 ]; then   # SKIP_LINT=1 only for negative-proof runs (drift the runtime test must catch)
    "$ROOT/scripts/lint-logging.sh" && "$ROOT/scripts/test-scan-controls.sh" >/dev/null && "$ROOT/scripts/lint-controls.sh" || return 1
  fi
  "$ROOT/scripts/llama-xcframework.sh" >/dev/null
  (cd "$ROOT" && xcodegen generate --quiet)
  local log="$ROOT/build/logs/test.log"
  # RemoteVisionTests talks to real Mac servers (with and without the vision projector).
  # Needed when the run includes that suite: named explicitly, or unfiltered (no -only-testing).
  local vision=0
  case "$*" in *RemoteVisionTests*|*RemoteToolTests*) vision=1 ;; *-only-testing*) ;; *) vision=1 ;; esac
  if [ $vision = 1 ]; then
    # Holder = this script's pid; down also runs on INT/TERM (budget abort via timeout, Ctrl-C), and a holder whose
    # process died is pruned by the next `up`/`down`, so servers are never orphaned or stopped under another lane.
    trap '"$ROOT/scripts/vision-test-servers.sh" down $$ >/dev/null 2>&1' EXIT
    trap 'exit 130' INT TERM
    "$ROOT/scripts/vision-test-servers.sh" up $$ || return 1
  fi
  set +e
  xcodebuild -project "$ROOT/Volocal.xcodeproj" -scheme Volocal -destination "id=${SIM:-$DEVICE}" \
    -configuration Debug -derivedDataPath "$DERIVED" -allowProvisioningUpdates "$@" test >"$log" 2>&1
  local rc=$?
  set -e
  if [ $vision = 1 ]; then "$ROOT/scripts/vision-test-servers.sh" down $$ >/dev/null 2>&1; trap - EXIT; fi
  grep -E "Test Case .*(passed|failed)|error:|Executed [0-9]+ test|TEST (SUCCEEDED|FAILED)|✔|✘|Test run with" "$log" | tail -80
  # 0 executed tests is a failure, never a silent pass (filter typo, host never launched, ...).
  local executed
  executed=$(grep -oE "Executed [0-9]+ tests?" "$log" | tail -1 | grep -oE "[0-9]+" || echo 0)
  if [ "$rc" -eq 0 ] && [ "${executed:-0}" -eq 0 ]; then
    echo "TEST FAILURE: build succeeded but 0 tests were executed (see $log)"; return 2
  fi
  return $rc
}

pulllogs() {  # [local-subdir]
  local dest="$EVIDENCE/${1:-logs}"
  rm -rf "$dest"; mkdir -p "$dest"
  copy_from "Documents/harness/logs" "$dest" && echo "$dest"
}

sub="${1:-}"; shift || true
case "$sub" in install|launch|deploy|terminate|running|ensure|test|cmd|state|shot|logs|logpull|pull) "$ROOT/scripts/device-lock.sh" check || exit 1 ;; esac
case "$sub" in deploy|test|cmd|state|shot|logs|logpull) preflight ;; esac
case "$sub" in
  lockstate) preflight; echo unlocked ;;
  logpull) pulllogs "$@" ;;
  lock-verdict) lock_verdict "$1" ;;       # unit-test hooks
  derive-timeout) derive_timeout "$1" "$2" ;;
  build) build ;;
  install) install ;;
  launch) launch "$@" ;;
  deploy)
    # Build and install only when the sources or the configuration changed since the last install on this target:
    # every check calls deploy, and a no-op rebuild + reinstall per check cost minutes per phone session.
    stamp="$STAMP"
    want="$ROOT ${VOLOCAL_LOCK_OWNER:-} $CONFIG $( (cd "$ROOT" && { git rev-parse HEAD; git status --porcelain -- Volocal project.yml Packages 2>/dev/null; git diff -- Volocal project.yml Packages 2>/dev/null; }) | shasum | cut -d' ' -f1)"
    # Checks that run concurrently all call deploy: one builds at a time (two xcodegen runs collide), the rest then find the stamp current.
    dl="$ROOT/build/deploy.lock"; mkdir -p "$ROOT/build"; until mkdir "$dl" 2>/dev/null; do sleep 2; done; trap 'rmdir "$dl" 2>/dev/null' EXIT
    if [ "$(cat "$stamp" 2>/dev/null)" = "$want" ]; then echo "BUILD UP TO DATE"; echo "INSTALLED (unchanged)"
    else rm -f "$stamp"; build; install; echo "$want" > "$stamp"; fi
    rmdir "$dl" 2>/dev/null; trap - EXIT
    launch "$@" ;;
  terminate) terminate ;;
  running) app_running && echo RUNNING || { echo NOT-RUNNING; exit 1; } ;;
  ensure) ensure_running ;;
  cmd) cmd "$@" ;;
  state) cmd state ;;
  shot) shot "$@" ;;
  logs) logs "$@" ;;
  push|put) copy_to "$1" "$2" && echo "$2" ;;   # local file -> path inside the app container (device or Simulator)
  pull) copy_from "$1" "$2" && echo "$2" ;;
  test) runtests "$@" ;;
  *) sed -n 2,15p "$0"; exit 1 ;;
esac
