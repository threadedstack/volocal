#!/usr/bin/env bash
# Per-worktree iOS Simulator for checks tagged `target: sim` (see scripts/checks.py).
# Each worktree (main, every lane) gets its own simulator "Volocal-<worktree dir name>" on the newest
# installed iOS runtime, so lanes never share one and never wait for the iPhone.
#   scripts/sim.sh udid       # create if missing, boot if needed, print its UDID
#   scripts/sim.sh delete     # delete this worktree's simulator
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="Volocal-$(basename "$ROOT")"
TYPE="${VOLOCAL_SIM_TYPE:-com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max}"

runtime() {
  xcrun simctl list runtimes -j | python3 -I -c '
import json,sys
rs=[r for r in json.load(sys.stdin)["runtimes"] if r["platform"]=="iOS" and r["isAvailable"]]
rs.sort(key=lambda r:[int(x) for x in r["version"].split(".")])
print(rs[-1]["identifier"] if rs else "")'
}
find_udid() {   # newest-runtime device with our name
  xcrun simctl list devices -j | python3 -I -c '
import json,sys
rt,name=sys.argv[1],sys.argv[2]
for d in json.load(sys.stdin)["devices"].get(rt,[]):
    if d["name"]==name and d["isAvailable"]: print(d["udid"]); break' "$1" "$NAME"
}

case "${1:-}" in
  udid)
    rt="$(runtime)"; [ -n "$rt" ] || { echo "no iOS simulator runtime installed (xcodebuild -downloadPlatform iOS)" >&2; exit 1; }
    u="$(find_udid "$rt")"
    [ -n "$u" ] || u="$(xcrun simctl create "$NAME" "$TYPE" "$rt")"
    xcrun simctl bootstatus "$u" -b >/dev/null 2>&1 || true
    echo "$u" ;;
  delete)
    for u in $(xcrun simctl list devices | awk -v n="$NAME" -F'[()]' '$0 ~ n" \\(" {print $2}'); do xcrun simctl delete "$u"; done ;;
  *) sed -n 2,7p "$0"; exit 1 ;;
esac
