#!/usr/bin/env bash
# V03 on-device validation: camera capture. The real sensor delivers frames (>= 10 fps) from the front and the back
# camera, a saved frame is a real image (not one value), the echo canceller stays on while the camera runs and a voice
# turn completes, and the camera stops in the background and resumes in the foreground. Camera settings drive the
# session (mode off stops it).
# covers: Volocal/Vision Volocal/Settings/CameraSettingsView.swift Volocal/App/SettingsStore.swift Volocal/App/SceneTracker.swift
# covers: Volocal/Debug/HarnessCommandsCamera.swift VolocalUITests/CameraPermissionUITest.swift scripts/uitest.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and models on the phone. Evidence -> docs/ai/evidence/V03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/V03"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# wait up to $3 s for the python expression over camera_state's r (written to $EV/$1.json)
waitcam() {
  for _ in $(seq 1 "$3"); do c "$1" camera_state '{}'
    python3 -I - "$EV/$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
  sleep 1; done; return 1
}

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 01-permission camera_permission '{}'
if python3 -I -c "import json,sys; d=json.load(open('$EV/01-permission.json')); r=d.get('result',d); sys.exit(0 if r['permission']=='notDetermined' else 1)"; then
  echo "== camera permission not asked yet: CameraPermissionUITest taps Allow"
  scripts/uitest.sh -only-testing:VolocalUITests/CameraPermissionUITest > "$EV/uitest.log" 2>&1 || { echo "FAIL CameraPermissionUITest"; tail -5 "$EV/uitest.log"; fail=1; }
  $D deploy > "$EV/deploy2.log" 2>&1; c 00-ready2 wait_ready '{"timeout":240}' 260
  c 01-permission camera_permission '{}'
fi
ck "$EV/01-permission.json" 'r["permission"]=="authorized"' "camera permission is authorized"

for pos in front back; do
  c "10-$pos" camera "{\"force\":true,\"mode\":\"onRequest\",\"position\":\"$pos\"}"
  ck "$EV/10-$pos.json" 'r["settled"] and r["running"] and r["position"]=="'"$pos"'"' "$pos camera running"
  waitcam "11-$pos-state" 'r["framesPerSec"]>=10' 20 && echo "PASS $pos sensor delivers >= 10 fps" || { echo "FAIL $pos sensor fps"; fail=1; }
  c "12-$pos-frame" camera_frame '{"save":true}'
  ck "$EV/12-$pos-frame.json" 'r["stddev"]>2 and r["distinctRed"]>8 and r["max"]>r["min"]' "$pos frame is a real image (not one value)"
  $D pull Documents/harness/vision/last.png "$EV/V03-$pos.png" >/dev/null 2>&1 || { echo "FAIL pull $pos frame"; fail=1; }
done
cp "$EV/11-front-state.json" "$EV/V03-camera-state.json"

echo "== upright frames, both cameras, portrait and landscape (inspect docs/ai/evidence/V03/V03-<camera>-<orientation>.png)"
c 15-lock set_setting '{"key":"face.orientation","value":"auto"}'
for orient in portrait landscape; do
  c "15-rotate-$orient" rotate "{\"to\":\"$orient\"}"; c "15-await-$orient" await_orientation "{\"to\":\"$orient\",\"timeoutMs\":5000}"
  for pos in front back; do
    c "16-$pos-$orient" camera "{\"force\":true,\"mode\":\"onRequest\",\"position\":\"$pos\"}"
    waitcam "16-$pos-$orient-state" 'r["running"] and r["framesPerSec"]>=10' 20 || { echo "FAIL $pos $orient not running"; fail=1; }
    c "17-$pos-$orient" camera_frame '{"save":true}'
    ck "$EV/17-$pos-$orient.json" '(r["height"]>r["width"]) == ("'"$orient"'"=="portrait")' "$pos frame in $orient is $orient-shaped"
    $D pull Documents/harness/vision/last.png "$EV/V03-$pos-$orient.png" >/dev/null 2>&1 || { echo "FAIL pull $pos $orient"; fail=1; }
  done
done
c 18-back-to-portrait rotate '{"to":"portrait"}'

echo "== aecActive stays true while the camera runs, and a voice turn completes"
c 19-reset reset_chat '{}'
$D state > "$EV/19-state.json" 2>&1
python3 -I -c "import json; d=json.load(open('$EV/19-state.json')); r=d.get('result',d); import sys; sys.exit(0 if r['stt']['listening'] else 1)" || c 19-listen toggle_listening '{}'
sleep 2
c 20 camera '{"force":true,"mode":"onRequest","position":"front"}'
waitcam 20-running 'r["running"]' 15 && echo "PASS camera running" || { echo "FAIL camera not running"; fail=1; }
$D state > "$EV/20-state.json" 2>&1
ck "$EV/20-state.json" 'r["camera"]["running"] and r["stt"]["aecActive"]' "aecActive true right after the camera started (before any turn)"
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source "$(scripts/make-utterance.sh "Say the word ready." --gap-ms 300 --out build/utterances/v03-ready.aiff)" --destination Documents/v03-ready.aiff --quiet >/dev/null 2>&1
c 22-inject inject_audio '{"path":"v03-ready.aiff"}' 60
c 22-turn wait_turn '{"timeout":90}' 100
ck "$EV/22-turn.json" 'isinstance(r,str) and len(r.strip())>0' "voice turn completed with the camera running"
$D state > "$EV/V03-aec.json" 2>&1
ck "$EV/V03-aec.json" 'r["camera"]["running"] and r["stt"]["aecActive"]' "aecActive still true after the turn"

echo "== background and foreground"
xcrun devicectl device process launch --device "$DEV" --quiet com.apple.Preferences >/dev/null 2>&1 || { echo "FAIL launch Preferences"; fail=1; }
sleep 4
xcrun devicectl device process launch --device "$DEV" --quiet com.threadedstack.volocal >/dev/null 2>&1 || { echo "FAIL return to app"; fail=1; }
c 30-ready wait_ready '{"timeout":60}' 80
$D logpull v03-bg >/dev/null 2>&1
grep -hE "\[camera\] (start|stop)|\[ui\] scene (background|active)" build/evidence/v03-bg/*.log > "$EV/V03-background-log.txt"
python3 -I - "$EV/V03-background-log.txt" <<'PY' && echo "PASS camera stopped while backgrounded, then restarted" || { echo "FAIL no camera stop in the background / start after it"; fail=1; }
import sys,re
L=open(sys.argv[1]).read().splitlines()
stop=[i for i,l in enumerate(L) if "[camera] stop" in l and "foreground=false" in l]
start=[i for i,l in enumerate(L) if "[camera] start" in l and i>(stop[0] if stop else 10**9)]
sys.exit(0 if stop and start else 1)
PY
waitcam 31-resumed 'r["running"] and r["framesPerSec"]>=10' 20 && echo "PASS frames resume after foreground" || { echo "FAIL frames did not resume"; fail=1; }

echo "== mode off stops the camera"
c 40-off camera '{"mode":"off"}'
ck "$EV/40-off.json" 'r["settled"] and not r["running"]' "mode off: session stopped"
c 41-restore camera '{"force":false,"mode":"onRequest","position":"front"}' >/dev/null

[ $fail = 0 ] && echo "V03 PASS" || { echo "V03 FAIL"; exit 1; }
