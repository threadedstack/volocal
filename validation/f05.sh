#!/usr/bin/env bash
# F05 on-device validation: every mood's extra is lit in the face state and visible in pixels (extras-on vs the same
# frozen frame with extras forced to 0), and the worst-case particle moods (love, sleepy) render >= 55 Hz (Perf build).
# covers: Volocal/Face Volocal/Debug/HarnessCommandsFace.swift Volocal/App/FaceHomeView.swift
# serial-audio
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${F05_EVIDENCE:-$ROOT/docs/ai/evidence/F05}"; mkdir -p "$OUT"
D=scripts/device.sh
fail=0
py() { python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
# A dead app process can never recover inside this check: stop at once instead of hammering it until the budget ends.
c() {
  local name="$1"; shift
  $D cmd "$@" > "$OUT/$name.json" 2>&1
  if grep -q '"appRunning" *: *false' "$OUT/$name.json"; then echo "FAIL $name: app process is not running (crashed); aborting"; exit 1; fi
}

CONFIG="${F05_CONFIG:-Perf}" $D deploy > "$OUT/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# The checks below look at the bare face: overlays at their defaults (off), whatever the phone was left with.
c 00-defaults1 set_setting '{"key":"face.transcript","value":false}'
c 00-defaults2 set_setting '{"key":"face.metricsOverlay","value":false}'

# mood:extra pairs (the extra's lane must be > 0 in the live face state, and paint pixels in its region)
for pair in sad:tears love:hearts scared:sweat sleepy:zzz confused:question angry:angerMark embarrassed:blush amazed:sparkles; do
  m="${pair%%:*}"; x="${pair##*:}"
  c "mood-$m" set_mood "{\"mood\":\"$m\",\"intensity\":3}"; sleep 1.2
  $D state > "$OUT/state-$m.json" 2>&1
  grep -q '"appRunning" *: *false' "$OUT/state-$m.json" && { echo "FAIL state-$m: app process is not running (crashed); aborting"; exit 1; }
  py "$OUT/state-$m.json" "r['face']['mood']=='$m' and r['face']['extras']['$x']>0" "$m: face.extras.$x > 0"
  c "diff-$m" extras_diff "{\"extra\":\"$x\",\"name\":\"F05-$m\"}" 30
  py "$OUT/diff-$m.json" "r['extra']=='$x' and r['regionRMSE']>0.01" "$m: $x changes pixels in its region (RMSE > 0.01)"
  $D pull "Documents/harness/outbox/F05-$m.png" "$OUT/F05-$m.png" >/dev/null 2>&1 || { echo "FAIL pull F05-$m.png"; fail=1; }
done

# Worst-case particle moods keep the render rate.
for m in love sleepy; do
  c "mood-$m-fps" set_mood "{\"mood\":\"$m\",\"intensity\":3}"; sleep 1.2
  c "fps-$m" fps '{"seconds":8}' 60
  py "$OUT/fps-$m.json" 'r["renderHz"]>=55 and r["p95FrameMs"]<=20 and r["allocsPerFrame"]<=r["baselineAllocsPerFrame"]+50 and r["heapGrowthKB"]<=1024' "fps with $m extras: >=55 Hz, p95<=20 ms, allocs<=baseline+50, no heap growth"
done
c reset set_mood '{"mood":"neutral"}'
exit $fail
