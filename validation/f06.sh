#!/usr/bin/env bash
# F06 on-device validation: after load the root is the bare face; tap toggles the drawer (mic, chip, Settings,
# transcript, metrics); status dot only when degraded; transcript overlay is opt-in; scene counters and keepAwake
# switch on background/foreground; keep-awake is on (idle timer disabled) so the screen cannot auto-lock.
# covers: Volocal/App Volocal/Pipeline/PipelineView.swift Volocal/Pipeline/TranscriptModel.swift Volocal/Debug/MetricsOverlay.swift Volocal/Debug/HarnessCommandsFace.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/F06/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/F06"; mkdir -p "$EV"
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
st() { $D state > "$EV/$1.json" 2>&1; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
ui() { c "$1" ui_action "{\"id\":\"$2\"}"; sleep 0.6; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# The checks below look at the bare face: overlays at their defaults (off), whatever the phone was left with.
c 00-defaults1 set_setting '{"key":"face.transcript","value":false}'
c 00-defaults2 set_setting '{"key":"face.metricsOverlay","value":false}'
c 00-local set_llm_mode '{"mode":"localOnly"}'   # the chip assertions below are for the local route

# Bare face: nothing else on screen, keep-awake on.
st 01-state-face
ck "$EV/01-state-face.json" 'r["ui"]["screen"]=="face" and r["ui"]["drawerVisible"]==False and r["ui"]["transcriptVisible"]==False and r["ui"]["metricsVisible"]==False and r["ui"]["idleTimerDisabled"]==True and r["ui"]["statusDot"]==(r["ui"]["route"]!="ok" or r["metrics"]["thermal"] in ("Serious","Critical"))' "root is the bare face: no drawer/transcript/metrics; dot only for fallback or serious thermal; idleTimerDisabled=true"
c 02-snap face_snapshot '{"name":"F06-face"}'
ck "$EV/02-snap.json" 'r["corners"]==["#000000"]*4 and r["eyeRegionLuminance"]>0.05' "face screenshot: black corners, glowing eyes"
$D pull "Documents/harness/outbox/F06-face.png" "$EV/F06-face.png" >/dev/null 2>&1 || { echo "FAIL pull F06-face"; fail=1; }

# Status dot only on fallback.
c 03-fallback set_route_status '{"kind":"fallback","detail":"timeout"}'; sleep 0.5
st 03-state-fallback
ck "$EV/03-state-fallback.json" 'r["ui"]["statusDot"]==True and r["ui"]["chip"]=="Fallback: local"' "fallback: status dot on, chip says Fallback: local"
shot F06-fallback
c 03-ok set_route_status '{"kind":"ok"}'

# Tap toggles the drawer.
ui 04-open face.toggleDrawer
st 04-state-drawer
ck "$EV/04-state-drawer.json" 'r["ui"]["drawerVisible"]==True and r["ui"]["chip"]=="Local"' "tap opens the drawer; chip says Local"
shot F06-drawer
ui 05-transcript-on drawer.transcript
ui 05-metrics-on drawer.metrics
st 05-state-toggles
ck "$EV/05-state-toggles.json" 'r["ui"]["transcriptVisible"]==True and r["ui"]["metricsVisible"]==True' "drawer toggles turn transcript and metrics on"
ui 06-settings drawer.settings
st 06-state-settings
ck "$EV/06-state-settings.json" 'r["ui"]["settingsPresented"]==True' "drawer Settings button opens settings"
c 06-close close_settings '{}'; sleep 0.6
ui 07-close face.toggleDrawer
st 07-state-closed
ck "$EV/07-state-closed.json" 'r["ui"]["drawerVisible"]==False' "second tap closes the drawer"

# Transcript overlay over the face during a real streamed turn.
c 08-turn inject_transcript '{"text":"Tell me about your day."}'
sleep 6; shot F06-transcript
c 08-wait wait_turn '{"timeout":120}' 140
ui 09-open face.toggleDrawer
ui 09-transcript-off drawer.transcript
ui 09-metrics-off drawer.metrics
ui 09-close face.toggleDrawer
st 09-state-reset
ck "$EV/09-state-reset.json" 'r["ui"]["transcriptVisible"]==False and r["ui"]["metricsVisible"]==False and r["ui"]["drawerVisible"]==False' "overlays off again (defaults)"

# Background/foreground: Preferences in front, then Volocal back (same process). Counters +1, keepAwake off then on.
st 10-state-before
xcrun devicectl device process launch --device "$DEV" com.apple.Preferences > "$EV/10-launch-prefs.log" 2>&1
sleep 4
xcrun devicectl device process launch --device "$DEV" com.threadedstack.volocal > "$EV/10-launch-volocal.log" 2>&1
c 10-ping ping '{}' 60
st 10-state-after
ck "$EV/10-state-after.json" 'r["ui"]["idleTimerDisabled"]==True' "after foreground: idleTimerDisabled=true again"
python3 -I - "$EV/10-state-before.json" "$EV/10-state-after.json" <<'PY' || fail=1
import json,sys
b,a=[json.load(open(p)) for p in sys.argv[1:3]]; b=b.get("result",b)["ui"]; a=a.get("result",a)["ui"]
ok=a["backgroundCount"]==b["backgroundCount"]+1 and a["foregroundCount"]==b["foregroundCount"]+1
print(("PASS " if ok else "FAIL ")+"backgroundCount %d->%d foregroundCount %d->%d"%(b["backgroundCount"],a["backgroundCount"],b["foregroundCount"],a["foregroundCount"])); sys.exit(0 if ok else 1)
PY
$D logpull f06logs > /dev/null 2>&1
LOG=$(ls -t build/evidence/f06logs/*.log 2>/dev/null | head -1)
grep -E "\[ui\] (keepAwake|scene)" "$LOG" > "$EV/ui-log.txt"
python3 -I - "$EV/ui-log.txt" <<'PY' || fail=1
import sys
L=[l.strip() for l in open(sys.argv[1])]
idx=lambda s,start=0: next((i for i in range(start,len(L)) if s in L[i]),-1)
bg=idx("scene background"); off=idx("keepAwake=off",bg); act=idx("scene active",bg); on=idx("keepAwake=on",act)
ok=min(bg,off,act,on)>=0 and bg<off and act>bg and on>act
print(("PASS " if ok else "FAIL ")+"log: scene background, keepAwake=off, scene active, keepAwake=on"); sys.exit(0 if ok else 1)
PY

# Keep-awake: the idle timer is off, so Auto-Lock cannot fire; the device is unlocked and the app answers.
$D lockstate > "$EV/11-lockstate-after.txt" 2>&1
grep -q unlocked "$EV/11-lockstate-after.txt" && echo "PASS device unlocked with the app on screen" || { echo "FAIL device locked"; fail=1; }
c 11-ping ping '{}' 60
ck "$EV/11-ping.json" 'r["pong"]==True' "ping answers after idle"
c 11-lock lock_status '{}'
ck "$EV/11-lock.json" 'r["isIdleTimerDisabled"]==True and r["applicationState"]=="active"' "after idle: app active, idleTimerDisabled=true"
st 11-state-after-wait
shot F06-after-wait
exit $fail
