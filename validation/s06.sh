#!/usr/bin/env bash
# covers: Volocal/Settings Volocal/Face Volocal/App/SettingsStore.swift Volocal/Debug/HarnessCommandsFace.swift
# serial-audio
# S06 on-device validation (Settings > Face): the accent colour (preset tap and hex field) recolours the live face,
# micro-motion off holds the saccade and drift at zero, sleep-after drives the sleepy phase (a short delay reaches it, Off
# never does), the transcript and metrics toggles drive the overlays, and "Browse every mood" opens the gallery from Settings.
# Evidence -> docs/ai/evidence/S06/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S06"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "$EV"/*.json
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
# wait until a python expression over the state's `r` holds (<= $3 s)
waitstate() {
  for _ in $(seq 1 "$3"); do st "$1"; python3 -I - "$EV/$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
  sleep 1; done; return 1
}

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-reset reset_chat '{}'
c 00-defaults set_setting '{"key":"face.accentHex","value":"#4FC3F7"}'
c 00-defaults2 set_setting '{"key":"face.idleMotion","value":true}'
c 00-defaults3 set_setting '{"key":"face.sleepAfterSec","value":120}'
c 00-defaults4 set_setting '{"key":"face.transcript","value":false}'
c 00-defaults5 set_setting '{"key":"face.metricsOverlay","value":false}'

# 1. The Face tab and its controls.
c 01-open open_settings '{"tab":"face"}'; sleep 1
c 01-tree ui_tree '{}'
ck "$EV/01-tree.json" 'all(any(e["id"]==i for e in r) for i in ["face.accentHex","face.accent.pink","settings.face.openGallery","face.idleMotion","face.sleep.off","face.sleep.30","face.overlay.transcript","face.overlay.metrics"])' "ui_tree lists the Face tab controls"
shot S06-tab

# 2. Accent: a preset tap and the hex field both land in the settings and on the face (what the eyes use).
c 02-pink ui_action '{"id":"face.accent.pink"}'
waitstate 02-state 'r["face"]["accent"]=="#FF4488" and r["settings"]["face"]["accentHex"]=="#FF4488"' 15 && echo "PASS preset tap sets #FF4488 (face_state.accent + persisted setting)" || { echo "FAIL preset accent"; fail=1; }
shot S06-pink-tab
c 02-close close_settings '{}'; sleep 1
shot S06-pink
c 02-open open_settings '{"tab":"face"}'; sleep 1
c 02-hex ui_set_text '{"id":"face.accentHex","text":"22cc88"}'
waitstate 02-state-hex 'r["face"]["accent"]=="#22CC88"' 15 && echo "PASS hex field accepts 22cc88 -> #22CC88" || { echo "FAIL hex accent"; fail=1; }
c 02-hex-bad ui_set_text '{"id":"face.accentHex","text":"zzz"}'
st 02-state-bad
ck "$EV/02-state-bad.json" 'r["face"]["accent"]=="#22CC88"' "an invalid hex (zzz) leaves the accent unchanged"
c 02-reset ui_action '{"id":"face.accent.cyan"}'

# 3. Micro-motion: off -> saccade and drift stay 0 across 5 s; on -> they move.
c 03-off ui_action '{"id":"face.idleMotion"}'
waitstate 03-state-off 'r["face"]["idleMotion"] is False' 10 && echo "PASS toggle turns micro-motion off" || { echo "FAIL idleMotion toggle"; fail=1; }
c 03-rec-off record_state '{"seconds":5,"intervalMs":100,"keys":["face.saccade.x","face.saccade.y","face.drift.x","face.drift.y"]}' 20
python3 -I - "$EV/03-rec-off.json" <<'PY' && echo "PASS micro-motion off: saccade and drift are 0 over 5 s" || { echo "FAIL saccade/drift not zero"; exit 1; }
import json,sys
s=json.load(open(sys.argv[1]))["result"]["samples"]
assert len(s)>=20, len(s)
vals=[abs(v) for x in s for v in x["values"].values() if isinstance(v,(int,float))]
assert len(vals)>=80 and max(vals)==0, max(vals)
PY
c 03-on ui_action '{"id":"face.idleMotion"}'
c 03-rec-on record_state '{"seconds":5,"intervalMs":100,"keys":["face.drift.x","face.drift.y"]}' 20
python3 -I - "$EV/03-rec-on.json" <<'PY' && echo "PASS micro-motion on: the gaze drifts" || { echo "FAIL no drift with micro-motion on"; exit 1; }
import json,sys
s=json.load(open(sys.argv[1]))["result"]["samples"]
assert max(abs(v) for x in s for v in x["values"].values() if isinstance(v,(int,float)))>0.005
PY
c 03-close close_settings '{}'

# 4. Sleep after: a short delay reaches the sleepy phase; Off never does.
c 04-short set_setting '{"key":"face.sleepAfterSec","value":5}'
waitstate 04-sleepy 'r["face"]["phase"]=="sleepy"' 25 && echo "PASS sleepAfterSec=5 -> phase sleepy" || { echo "FAIL face never fell asleep"; fail=1; }
shot S06-sleepy
c 04-off set_setting '{"key":"face.sleepAfterSec","value":"off"}'
c 04-scale set_setting '{"key":"debug.sleepScale","value":24}'
sleep 8
st 04-state-off
ck "$EV/04-state-off.json" 'r["face"]["phase"]!="sleepy" and r["face"]["sleepAfter"]==0' "Off: after 8 s (scale 24) the face is awake"
c 04-unscale set_setting '{"key":"debug.sleepScale","value":1}'
c 04-restore set_setting '{"key":"face.sleepAfterSec","value":120}'

# 5. Overlays and the gallery through the real tab controls.
c 05-open open_settings '{"tab":"face"}'; sleep 1
c 05-transcript ui_action '{"id":"face.overlay.transcript"}'
c 05-metrics ui_action '{"id":"face.overlay.metrics"}'
waitstate 05-state 'r["ui"]["transcriptVisible"] is True and r["ui"]["metricsVisible"] is True' 10 && echo "PASS transcript and metrics toggles" || { echo "FAIL overlay toggles"; fail=1; }
c 05-close close_settings '{}'; sleep 1
shot S06-overlays
c 05-open2 open_settings '{"tab":"face"}'; sleep 1
c 05-t2 ui_action '{"id":"face.overlay.transcript"}'
c 05-m2 ui_action '{"id":"face.overlay.metrics"}'
c 05-gallery ui_action '{"id":"settings.face.openGallery"}'
waitstate 05-gstate 'r["gallery"]["presented"] is True and r["ui"]["settingsPresented"] is False and r["ui"]["transcriptVisible"] is False and r["ui"]["metricsVisible"] is False' 15 && echo "PASS openGallery presents the gallery from Settings (overlays toggled back off)" || { echo "FAIL gallery from settings"; fail=1; }
shot S06-gallery-in-settings
c 05-done ui_action '{"id":"gallery.done"}'
c 06-restore-accent set_setting '{"key":"face.accentHex","value":"#4FC3F7"}'
exit $fail
