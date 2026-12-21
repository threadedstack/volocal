#!/usr/bin/env bash
# F04 on-device validation: the robot face is the main screen, set_mood changes it, and it renders >= 55 Hz
# (idle, speaking, LLM prefill, LLM decode) with p95 <= 20 ms and no per-frame allocation growth (Perf build).
# covers: Volocal/Face Volocal/App/FaceHomeView.swift Volocal/App/ContentView.swift Volocal/Debug/HarnessCommandsFace.swift
# covers: Volocal/Debug/NetHook/VLAllocCount.c Volocal/Debug/MetricsOverlay.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Deploys the Perf build; models must be downloaded.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${F04_EVIDENCE:-$ROOT/docs/ai/evidence/F04}"; mkdir -p "$OUT"
D=scripts/device.sh
fail=0
py() { python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local name="$1"; shift; $D cmd "$@" > "$OUT/$name.json" 2>&1; }

CONFIG=Perf $D deploy > "$OUT/F04-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 01-ready wait_ready '{"timeout":240}' 260

# The face is what is on screen, not a chat: snapshot with corner pixels black and glowing eyes.
c 02-neutral face_snapshot '{"name":"F04-neutral"}'
py "$OUT/02-neutral.json" 'r["corners"]==["#000000"]*4 and r["eyeRegionLuminance"]>0.05' "face on screen: corner pixels #000000, eye luminance>0.05"
c 03-mood-happy set_mood '{"mood":"happy"}'; sleep 1.2
c 04-happy face_snapshot '{"name":"F04-happy"}'
py "$OUT/04-happy.json" 'r["mood"]=="happy" and r["corners"]==["#000000"]*4 and r["eyeRegionLuminance"]>0.05' "set_mood happy renders"
c 05-mood-angry set_mood '{"mood":"angry","intensity":3}'; sleep 1.2
c 06-angry face_snapshot '{"name":"F04-angry"}'
$D state > "$OUT/07-state.json" 2>&1
py "$OUT/07-state.json" 'r["face"]["mood"]=="angry" and r["face"]["current"]["tintR"]>r["face"]["current"]["tintB"]+0.3 and r["ui"]["drawerVisible"]==False and r["ui"]["screen"]=="face"' "angry face: red tint reached, drawer closed, face is the screen"
for n in F04-neutral F04-happy F04-angry; do $D pull "Documents/harness/outbox/$n.png" "$OUT/$n.png" >/dev/null 2>&1 || { echo "FAIL pull $n.png"; fail=1; }; done
c 08-mood-reset set_mood '{"mood":"neutral"}'

# fps: idle, then speaking (looping TTS), then LLM prefill + decode.
c 10-fps-idle fps '{"seconds":6}' 60
py "$OUT/10-fps-idle.json" 'r["renderHz"]>=55 and r["p95FrameMs"]<=20 and r["allocsPerFrame"]<=r["baselineAllocsPerFrame"]+50 and r["heapGrowthKB"]<=1024' "fps idle: >=55 Hz, p95<=20 ms, allocs<=baseline+50, no heap growth"
( $D cmd tts_speak '{}' 90 > "$OUT/11-tts.json" 2>&1 & )
sleep 2
c 12-fps-tts fps '{"seconds":10}' 60
py "$OUT/12-fps-tts.json" 'r["renderHz"]>=55 and r["p95FrameMs"]<=20 and r["allocsPerFrame"]<=r["baselineAllocsPerFrame"]+50 and r["heapGrowthKB"]<=1024' "fps while speaking: >=55 Hz, p95<=20 ms, allocs<=baseline+50, no heap growth"
sleep 25
c 13-fps-llm fps '{"seconds":10,"withLLM":true}' 90
py "$OUT/13-fps-llm.json" 'r["gotFirstToken"] and r["prefill"]["renderHz"]>=55 and r["decode"]["renderHz"]>=55 and r["prefill"]["p95FrameMs"]<=20 and r["decode"]["p95FrameMs"]<=20 and r["allocsPerFrame"]<=r["baselineAllocsPerFrame"]+50' "fps during LLM prefill and decode: >=55 Hz, p95<=20 ms, allocs<=baseline+50"
python3 -c "
import json;r=json.load(open('$OUT/13-fps-llm.json'));r=r.get('result',r)
print('prefill',r['prefill']);print('decode',r['decode']);print('cpu',r['cpuPercent'],'heapGrowthKB',r['heapGrowthKB'],'config',r['config'])"
$D cmd wait_turn '{"timeout":120}' 140 > "$OUT/14-turn.json" 2>&1 || true
exit $fail
