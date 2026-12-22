#!/usr/bin/env bash
# F08 validation: the app runs in landscape as well as portrait and the orientation lock (Auto / Portrait /
# Landscape) holds, live and across a relaunch. In landscape the drawer, transcript, corner indicators, Settings,
# the mood gallery, the loading screen and onboarding all stay inside the safe area and off the eyes; turning
# keeps the mood, the conversation and the drawer as they were. Every screen is shown with -VolocalScreen, so no
# model is loaded and nothing is spoken or heard until the app is put back at the end.
# target: sim
# covers: Volocal/Face Volocal/App Volocal/Settings Volocal/Pipeline/PipelineView.swift Volocal/Models/OnboardingView.swift
# covers: Volocal/Debug/HarnessCommandsFace.swift Volocal/Debug/HarnessFrames.swift Volocal/Debug/MetricsOverlay.swift
# serial-audio
# (serial: it relaunches and rotates the app, so no other check may share the session.)
# Evidence -> docs/ai/evidence/F08/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/F08"; mkdir -p "$EV"
D=scripts/device.sh
fail=0
# ck '<python expr>' '<label>': J(name) is the result of $EV/<name>.json; ins(frame, state[, viewport]) = inside the
# safe rectangle (or inside the given frame); ui(name) = state.ui of a saved state.
ck() { python3 -I - "$EV" "$1" "$2" <<'PY' || fail=1
import json,sys
ev,expr,label=sys.argv[1:4]
def J(n):
    d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
def ui(n): return J(n)["ui"]
def safe(u):
    (w,h),(t,l,b,r)=u["size"],u["safeArea"]; return (l,t,w-r,h-b)
def ins(f,box,e=0.75):
    x0,y0,x1,y1=box if len(box)==4 and not isinstance(box,dict) else safe(box)
    return f[2]>0 and f[3]>0 and f[0]>=x0-e and f[1]>=y0-e and f[0]+f[2]<=x1+e and f[1]+f[3]<=y1+e
def box(f): return (f[0],f[1],f[0]+f[2],f[1]+f[3])
try: ok=bool(eval(expr))
except Exception as x: ok=False; label+=f" ({type(x).__name__}: {x})"
print(("PASS " if ok else "FAIL ")+label); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
set_() { $D cmd set_setting "{\"key\":\"$1\",\"value\":$2}" </dev/null >/dev/null 2>&1; }
lock() { set_ face.orientation "\"$1\""; }
turned() { c "$1" await_orientation "{\"to\":\"$2\",\"timeoutMs\":5000}"; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png" || { echo "FAIL shot $1"; fail=1; }; }

$D deploy -VolocalScreen face > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
st 00-before
# Whatever happens, the app goes back to Auto, portrait, its own overlay settings and its normal launch.
restore() {
  lock auto; $D cmd rotate '{"to":"portrait"}' >/dev/null 2>&1
  python3 -I - "$EV/00-before.json" <<'PY' | while read -r k v; do set_ "$k" "$v"; done
import json,sys
try: f=json.load(open(sys.argv[1]))["result"]["settings"]["face"]
except Exception: f={}
for k in ("transcript","metricsOverlay"): print("face."+k, "true" if f.get(k) else "false")
PY
  $D cmd set_thermal '{"state":"clear"}' >/dev/null 2>&1; $D cmd set_route_status '{"kind":"ok"}' >/dev/null 2>&1
  $D launch >/dev/null 2>&1
}
trap restore EXIT

case "${VOLOCAL_TARGET:-}" in sim) APP=build/DD-sim/Build/Products/Debug-iphonesimulator ;; *) APP=build/DerivedData/Build/Products/Debug-iphoneos ;; esac
rm -f "$EV/01-plist.json"; plutil -extract UISupportedInterfaceOrientations json -o "$EV/01-plist.json" "$APP/Volocal.app/Info.plist"
ck 'sorted(json.load(open(ev+"/01-plist.json")))==["UIInterfaceOrientationLandscapeLeft","UIInterfaceOrientationLandscapeRight","UIInterfaceOrientationPortrait"]' "the built app declares portrait and both landscape orientations"

# 1. Lock landscape: the app turns and the face fills the screen.
set_ face.transcript false; set_ face.metricsOverlay false
lock landscape; turned 10-turn landscape; st 10-state
ck 'ui("10-state")["orientation"]=="landscape" and ui("10-state")["size"][0]>ui("10-state")["size"][1] and ui("10-state")["orientationLock"]=="landscape" and sorted(ui("10-state")["supportedOrientations"])==["landscapeLeft","landscapeRight"]' "lock landscape: the app is in landscape and portrait is no longer supported"
c 11-snap face_snapshot '{"name":"F08-snap"}'
ck 'J("11-snap")["corners"]==["#000000"]*4 and J("11-snap")["eyeRegionLuminance"]>0.05' "landscape face: black corners, lit eyes"
shot F08-landscape

# 2. Drawer, transcript and the corner indicators in landscape; a turn keeps the state.
c 20-seed seed_history '{"messages":[{"role":"user","text":"Hi there"},{"role":"assistant","text":"Hello! Nice to see you."},{"role":"user","text":"Tell me a long story about a robot who learns to paint with watercolours on a rainy afternoon."}]}'
set_ face.transcript true; set_ face.metricsOverlay true
$D cmd set_thermal '{"state":"serious"}' >/dev/null 2>&1; $D cmd set_route_status '{"kind":"fallback","detail":"timeout"}' >/dev/null 2>&1
c 20-mood set_mood '{"mood":"amazed","intensity":3,"hold":600}'
c 20-drawer ui_action '{"id":"face.toggleDrawer"}'
st 21-land; c 21-hist wait_history '{"count":3,"timeout":3}'; c 21-frames ui_frames
lock portrait; turned 22-turn portrait; st 22-port; c 22-hist wait_history '{"count":3,"timeout":3}'; c 22-frames ui_frames
lock landscape; turned 23-turn landscape; st 23-land; c 23-hist wait_history '{"count":3,"timeout":3}'; c 23-frames ui_frames
ck 'ui("22-port")["orientation"]=="portrait" and ui("23-land")["orientation"]=="landscape"' "lock portrait then landscape: the app follows each"
ck 'all((J(s)["face"]["mood"],J(s)["face"]["intensity"],J(s)["pipeline"]["state"],J(s)["ui"]["drawerVisible"])==("amazed",3,J("21-land")["pipeline"]["state"],True) for s in ("21-land","22-port","23-land")) and all(isinstance(J(h),list) and len(J(h))==3 for h in ("21-hist","22-hist","23-hist"))' "turning keeps the mood, the pipeline state, the conversation and the open drawer"
ck 'all(k in J("22-frames") and ins(J("22-frames")[k],ui("22-port")) for k in ("drawer","face.statusDot","thermal.chip","metrics.bar"))' "portrait: drawer, status dot, thermal chip and metrics bar inside the safe area"
ck 'all(k in J("23-frames") and ins(J("23-frames")[k],ui("23-land")) for k in ("drawer","transcript","face.statusDot","thermal.chip","metrics.bar"))' "landscape: drawer, transcript, status dot, thermal chip and metrics bar inside the safe area"
ck 'J("23-frames")["drawer"][0]>=ui("23-land")["eyeSpan"][1]-0.75 and box(J("23-frames")["transcript"])[2]<=ui("23-land")["eyeSpan"][0]+0.75' "landscape: the drawer is right of the eyes and the transcript left of them"
shot F08-landscape-drawer
c 24-drawer ui_action '{"id":"face.toggleDrawer"}'

# 3. Settings > Face in landscape; the lock control; Auto.
c 30-open open_settings '{"tab":"face"}'; c 30-frames ui_frames; c 30-tree ui_tree; st 30-state
ck 'all(ins(J("30-frames")[k],(0,0)+tuple(ui("30-state")["size"])) for k in ("settings.header","settings.tabs")) and "face.orientation.caption" in J("30-frames")' "landscape settings: header and tabs on screen, the orientation caption shown"
ck '{"face.orientation.auto","face.orientation.portrait","face.orientation.landscape"}<={x["id"] for x in J("30-tree")}' "Settings > Face has the three orientation controls"
shot F08-landscape-settings
c 31-tap ui_action '{"id":"face.orientation.portrait"}'; turned 31-turn portrait; st 31-state
ck 'ui("31-state")["orientation"]=="portrait" and ui("31-state")["orientationLock"]=="portrait" and ui("31-state")["settingsPresented"]==True' "tapping Portrait turns the app with Settings still up"
c 32-refused rotate '{"to":"landscape"}'
ck 'json.load(open(ev+"/32-refused.json"))["ok"]==False and "orientation lock" in json.load(open(ev+"/32-refused.json"))["error"]' "locked to portrait: a turn to landscape is refused"
st 32-state
ck 'ui("32-state")["orientation"]=="portrait"' "locked to portrait: still portrait after the refused turn"
lock landscape; turned 33-turn landscape; lock auto; sleep 1; st 33-state
ck 'ui("33-state")["orientation"]=="landscape" and ui("33-state")["orientationLock"]=="auto" and sorted(ui("33-state")["supportedOrientations"])==["landscapeLeft","landscapeRight","portrait"]' "Auto: stays as it is and supports all three orientations"
c 34-port rotate '{"to":"portrait"}'; c 34-land rotate '{"to":"landscape"}'
ck 'J("34-port")["orientation"]=="portrait" and J("34-land")["orientation"]=="landscape"' "Auto: a turn to portrait and a turn to landscape both take effect"
c 35-close close_settings

# 4. Mood gallery in landscape, and turned to portrait while it is up.
lock landscape; turned 40-turn landscape
c 40-open open_gallery '{}' 30; c 40-frames ui_frames; st 40-state
ck 'all(ins(J("40-frames")[k],ui("40-state")) for k in ("gallery.preview","gallery.intensity","gallery.grid"))' "landscape gallery: preview, intensity control and grid inside the safe area"
ck 'J("40-frames")["gallery.preview"][3]>=150 and J("40-frames")["gallery.grid"][0]>=box(J("40-frames")["gallery.preview"])[2]' "landscape gallery: preview at least 150 pt tall, the grid to its right"
shot F08-landscape-gallery
lock portrait; turned 41-turn portrait; c 41-frames ui_frames; st 41-state
ck 'ui("41-state")["orientation"]=="portrait" and J("41-state")["gallery"]["presented"]==True and all(ins(J("41-frames")[k],ui("41-state")) for k in ("gallery.preview","gallery.grid"))' "gallery turned to portrait: still up, preview and grid inside the safe area"
lock landscape; turned 42-turn landscape
c 42-done ui_action '{"id":"gallery.done"}'

# 5. The lock holds across a relaunch.
set_ face.transcript false; set_ face.metricsOverlay false
$D cmd set_thermal '{"state":"clear"}' >/dev/null 2>&1; $D cmd set_route_status '{"kind":"ok"}' >/dev/null 2>&1
$D launch -VolocalScreen face >/dev/null; st 50-state
ck 'ui("50-state")["orientation"]=="landscape" and ui("50-state")["orientationLock"]=="landscape"' "relaunch with the lock on landscape: landscape from the first state"

# 6. Loading screen with an error, in landscape.
$D launch -VolocalScreen loading -VolocalScreenError "The model could not be loaded: not enough memory for this context size." >/dev/null; st 60-state; c 60-frames ui_frames
ck 'ui("60-state")["orientation"]=="landscape" and all(ins(J("60-frames")[k],ui("60-state")) and box(J("60-frames")[k])[2]<=ui("60-state")["eyeSpan"][0]+0.75 for k in ("loading.status","loading.error","loading.retry"))' "landscape loading screen: status, error and Retry inside the safe area, left of the eyes"
shot F08-landscape-loading

# 7. Onboarding in landscape: the download button can be reached.
$D launch -VolocalScreen onboarding >/dev/null; st 70-state; c 70-frames ui_frames
c 71-scroll onboarding_scroll '{"to":"download"}'; c 71-frames ui_frames
ck 'ui("70-state")["orientation"]=="landscape" and ins(J("70-frames")["onboarding.viewport"],ui("70-state"))' "landscape onboarding: landscape from the first state, viewport inside the safe area"
ck 'ins(J("71-frames")["onboarding.download"],box(J("71-frames")["onboarding.viewport"]))' "landscape onboarding: the download button scrolls into view"
shot F08-landscape-onboarding

# 8. Back to Auto and portrait.
$D launch -VolocalScreen face >/dev/null
lock auto; c 80-port rotate '{"to":"portrait"}'; st 80-state
ck 'ui("80-state")["orientation"]=="portrait" and ui("80-state")["orientationLock"]=="auto"' "restored: Auto, portrait"
shot F08-portrait
$D cmd log_flush >/dev/null 2>&1; $D logpull f08logs >/dev/null 2>&1
LOG=$(ls build/evidence/f08logs/*.log 2>/dev/null | sort | tail -1)
grep -h "\[ui\] orientationLock=" ${LOG:-/dev/null} | tail -3 > "$EV/F08-log.txt"
[ -s "$EV/F08-log.txt" ] && echo "PASS log: $(tail -1 "$EV/F08-log.txt" | sed 's/.*\[ui\]/[ui]/')" || { echo "FAIL log line [ui] orientationLock="; fail=1; }
exit $fail
