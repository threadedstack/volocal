#!/usr/bin/env bash
# X02: sustained performance pass on the iPhone (Perf build). Looping LLM turns with the face speaking and mood changes,
# sampled every 2 s (render rate, p95 frame, allocs/frame, footprint, CPU, thermal, memory warnings), then the same load
# with the thermal governor on (face must hold the reduced rate), then an `xctrace` Allocations recording of the app.
#   scripts/perf-run.sh                       # EVIDENCE=docs/ai/evidence/X02 SECONDS_RUN=180 GOV_SECONDS=30 TRACE_S=60
# Needs the device lock (VOLOCAL_LOCK_OWNER) and downloaded models. Exit 0 only when every threshold passes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="${EVIDENCE:-$ROOT/docs/ai/evidence/X02}"; mkdir -p "$EV"
RUN_S="${SECONDS_RUN:-180}"; GOV_S="${GOV_SECONDS:-30}"; TRACE_S="${TRACE_S:-60}"
D=scripts/device.sh
DEVICE="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
# xctrace takes the hardware UDID, not the CoreDevice identifier devicectl uses.
DEVJSON="$ROOT/build/perf-devices.json"; mkdir -p "$ROOT/build"
xcrun devicectl list devices --json-output "$DEVJSON" >/dev/null 2>&1
HW_UDID="$(python3 -I -c '
import json,sys
for x in json.load(open(sys.argv[1]))["result"]["devices"]:
    if sys.argv[2] in (x.get("identifier"), x.get("hardwareProperties",{}).get("udid")): print(x["hardwareProperties"]["udid"])' "$DEVJSON" "$DEVICE" 2>/dev/null)"
fail=0
check() {   # check <json> <label>: print thresholds, fail unless pass == true
  python3 -I - "$1" "$2" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
bad=[k for k,v in r.get("thresholds",{}).items() if not v]
print(("PASS " if r.get("pass") else "FAIL ")+sys.argv[2], {k:r.get(k) for k in ("config","renderHz","renderHzP5","p95FrameMs","allocsPerFrameMax","baselineAllocsPerFrame","footprintGrowthMB","maxThermal","memoryWarnings","turns")}, ("failed: "+",".join(bad)) if bad else "")
sys.exit(0 if r.get("pass") and r.get("config")=="Perf" else 1)
PY
}

CONFIG=Perf $D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > "$EV/ready.json" 2>&1 || { echo "FAIL wait_ready"; exit 1; }
$D cmd set_mood '{"mood":"neutral"}' >/dev/null 2>&1
$D cmd perf_run "{\"seconds\":$RUN_S}" $((RUN_S + 90)) > "$EV/X02-summary.json" 2>&1
check "$EV/X02-summary.json" "governor off: ${RUN_S}s sustained load"
$D pull "Documents/harness/outbox/X02-perf.csv" "$EV/X02-perf.csv" >/dev/null 2>&1 || { echo "FAIL pull X02-perf.csv"; fail=1; }
$D cmd perf_run "{\"seconds\":$GOV_S,\"governor\":\"on\",\"state\":\"serious\"}" $((GOV_S + 90)) > "$EV/X02-governor.json" 2>&1
check "$EV/X02-governor.json" "governor on (serious): reduced rate held"
$D pull "Documents/harness/outbox/X02-perf.csv" "$EV/X02-perf-governor.csv" >/dev/null 2>&1 || { echo "FAIL pull governor csv"; fail=1; }

# Allocation proof: xctrace Allocations on a fresh launch of the app (trace saved), then restore the normal launch.
$D terminate >/dev/null 2>&1
rm -rf "$EV/X02.trace"
if xcrun xctrace record --template Allocations --device "${HW_UDID:-$DEVICE}" --launch com.threadedstack.volocal --time-limit "${TRACE_S}s" --output "$EV/X02.trace" > "$EV/xctrace.log" 2>&1 && [ -e "$EV/X02.trace" ]; then
  echo "PASS xctrace saved: $EV/X02.trace"
else echo "FAIL xctrace (see $EV/xctrace.log)"; fail=1; fi
$D ensure >/dev/null 2>&1
exit $fail
