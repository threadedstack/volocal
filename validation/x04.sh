#!/usr/bin/env bash
# X04 ThermalGovernor on-device validation (plan X04). Runs against the installed build; needs the device lock.
# covers: Volocal/App/ThermalGovernor.swift
# covers: Volocal/App/ThermalChip.swift
# covers: Volocal/App/ContentView.swift
# covers: Volocal/Face/RobotFaceView.swift
# covers: Volocal/Face/FaceShapes.swift
# covers: Volocal/App/FaceHomeView.swift
# covers: Volocal/App/DrawerOverlay.swift
# covers: Volocal/STT/EnergyVADGate.swift
# covers: Volocal/STT/ASRControl.swift
# covers: Volocal/Debug/HarnessCommandsThermal.swift
# covers: Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/LLM/LLMManager.swift
# serial-audio
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV="$ROOT/docs/ai/evidence/X04"; mkdir -p "$EV" build/evidence
J() { python3 -I -c "import sys,json; d=json.load(sys.stdin); r=d['result']; $1"; }
cmd() {   # devicectl copy-to fails transiently now and then: retry (each try is a new command id)
  local n out rc=1
  for n in 1 2 3 4 5; do
    out=$($D cmd "$@") && rc=0 || rc=$?
    case "$out" in *"copy to device failed"*) sleep 2; continue ;; esac
    printf '%s\n' "$out"; return $rc
  done
  printf '%s\n' "$out"; return 1
}
fail() { echo "X04 FAIL: $*" >&2; exit 1; }
mic() {   # toggle the mic through the drawer button of the real face screen (drawer opened for the tap, closed again)
  local open
  open=$($D state | J 'print(r["ui"]["drawerVisible"])')
  [ "$open" = "True" ] || { cmd ui_action '{"id":"face.toggleDrawer"}' >/dev/null; sleep 0.7; }
  cmd ui_action '{"id":"drawer.mic"}' >/dev/null
  cmd ui_action '{"id":"face.toggleDrawer"}' >/dev/null; sleep 0.5
}
# Independent brightness readback: the panel backlight from the IORegistry over usbmux (pymobiledevice3), NOT the app's own
# UIScreen.brightness. Appended to X04-panel-brightness.json with a label.
PANEL="$EV/X04-panel-brightness.json"; [ -f "$PANEL" ] || echo '{}' > "$PANEL"
panel() {   # panel <label>
  local out i
  for i in 1 2 3; do
    out=$(timeout 90 pymobiledevice3 diagnostics ioregistry --ioclass AppleARMBacklight 2>/dev/null | python3 -I -c "
import sys,json
d=json.load(sys.stdin); d=d if isinstance(d,dict) else d[0]; p=d['IODisplayParameters']
print(p['brightness']['value'], p['BrightnessMilliNits']['value'])") && {
      python3 -I - "$PANEL" "$1" $out <<'PY'
import json,sys
f,l,b,n=sys.argv[1],sys.argv[2],int(sys.argv[3]),int(sys.argv[4])
d=json.load(open(f)); d[l]={"brightness65536":b,"milliNits":n,"source":"IORegistry AppleARMBacklight via pymobiledevice3 (independent of the app)"}
json.dump(d,open(f,"w"),indent=1)
PY
      echo "$out"; return 0; }
    sleep 2
  done
  fail "panel backlight readback failed"
}
nits() { python3 -I -c "import json; print(json.load(open('$PANEL'))['$1']['${2:-brightness65536}'])"; }   # the panel's brightness level (field brightness65536) or the physical output (field milliNits); both are asserted

$D ensure >/dev/null
cmd wait_ready '{}' 180 >/dev/null
SAMPLING0=$(cmd get_sampling | J 'print(json.dumps({"maxTokens": r["sampling"]["maxTokens"]}))')
cleanup() { cmd set_thermal '{"state":"clear","enabled":true,"vadGate":null,"idle":false}' >/dev/null 2>&1 || true
            cmd set_sampling "$SAMPLING0" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cmd set_thermal '{"userBrightness":0.8}' >/dev/null; sleep 2; panel baseline_0.8 >/dev/null    # a real user baseline (not a leftover dim) for every dim/restore below
cmd set_sampling '{"maxTokens":160}' >/dev/null    # above the thermal caps so the cap is observable

# 1. Real system state first (not forced): proves the governor follows ProcessInfo.thermalState.
cmd set_thermal '{"state":"clear"}' | J 'json.dump(r, open("'$EV'/X04-system.json","w"), indent=1); print("system state:", r["systemState"], "policy:", r["state"]); assert r["state"]==r["systemState"]'

# 2. Policy per forced state -> X04-policy.json (+ assertions on the reduced rate)
python3 -I - <<PY
import json
json.dump({}, open("$EV/X04-policy.json","w"))
PY
want_fps() { case $1 in nominal) echo 60;; fair) echo 30;; serious) echo 20;; critical) echo 15;; esac; }
for s in nominal fair serious critical; do
  cmd set_thermal "{\"state\":\"$s\",\"idle\":false}" > build/evidence/x04-$s.json
  python3 -I - "$s" "$(want_fps $s)" <<PY
import json,sys
s,fps=sys.argv[1],int(sys.argv[2])
r=json.load(open("$ROOT/build/evidence/x04-%s.json"%s))["result"]
assert r["state"]==s and r["faceFPS"]==fps, (s,r["state"],r["faceFPS"])
assert r["nctxChanged"] is False
p=json.load(open("$EV/X04-policy.json")); p[s]={k:v for k,v in r.items() if k!="transitions"}
json.dump(p,open("$EV/X04-policy.json","w"),indent=1)
print("policy",s,"fps",r["faceFPS"],"idle",r["faceFPSIdle"],"sleepy",r["faceFPSSleepy"],"maxTokens",r["maxTokensCap"],"threads",r["llmThreads"],"serial",r["serializeTTSAndLLM"],"vad",r["vadGateSTT"],"dim",r["dimBrightness"])
PY
done
NCTX0=$(cmd get_thermal | J 'print(r["nctx"])'); [ "$NCTX0" -gt 0 ] || fail "n_ctx unknown"

# 2b. Measured face render rate (TimelineView Canvas draws) at the reduced rate, per state and activity
python3 -I -c "import json; json.dump({}, open('$EV/X04-fps.json','w'))"
for row in "nominal false false 60" "fair false false 30" "serious false false 20" "critical false false 15" "nominal true false 24" "nominal false true 15" "serious true false 20" "critical false true 15"; do
  set -- $row
  cmd set_thermal "{\"state\":\"$1\",\"idle\":$2,\"sleepy\":$3}" >/dev/null; sleep 1
  cmd thermal_fps '{"seconds":4}' 30 > build/evidence/x04-fps-now.json
  python3 -I - "$1" "$2" "$3" "$4" <<PY
import json,sys
s,idle,sleepy,want=sys.argv[1],sys.argv[2],sys.argv[3],int(sys.argv[4])
r=json.load(open("$ROOT/build/evidence/x04-fps-now.json"))["result"]
assert r["requestedFPS"]==want, r
assert r["config"]=="Perf", ("fps evidence must be measured on the Perf build (R3-18)", r)
assert r["glow"]=={"nominal":"full","fair":"simplified","serious":"simplified","critical":"off"}[s], ("real face must follow the glow policy", s, r["glow"])
assert r["faceOnScreen"] and r["frames"]>=r["renderHz"]*r["seconds"]*0.9 and r["frames"]>10, ("the real RobotFaceView did not draw", r)
# measured Canvas rate must follow the request: not above it (+15%), and within 35% below it (the device may be loaded)
assert r["renderHz"] <= want*1.15 + 1, ("renders faster than the governor allows", s, idle, sleepy, r)
assert r["renderHz"] >= want*0.65, ("renders far below the request", s, idle, sleepy, r)
d=json.load(open("$EV/X04-fps.json")); d["%s idle=%s sleepy=%s"%(s,idle,sleepy)]=r
json.dump(d,open("$EV/X04-fps.json","w"),indent=1)
print("fps",s,"idle",idle,"sleepy",sleepy,"requested",r["requestedFPS"],"measured",r["renderHz"])
PY
done
cmd set_thermal '{"state":"clear","idle":false,"sleepy":false}' >/dev/null

# 2c. The real face follows the glow policy (full at nominal, simplified at fair, none at critical): pixel proof.
# Same mood and phase for every capture; two captures at one state give the animation noise floor.
cmd set_mood '{"mood":"happy"}' >/dev/null
for g in "nominal full" "nominal full2" "fair simplified" "critical off"; do
  set -- $g
  cmd set_thermal "{\"state\":\"$1\",\"idle\":false}" >/dev/null; sleep 2
  $D shot X04-glow-$2 >/dev/null; cp build/evidence/X04-glow-$2.png "$EV/X04-glow-$2.png"
done
# glow pixels = bright pixels outside the eye bodies: compare the sum of the faint halo (luma 4..60) around the eyes
python3 - "$EV" <<PY | tee "$EV/X04-glow-pixels.txt"
import sys, numpy as np
from PIL import Image
ev=sys.argv[1]
def halo(n):
    a=np.asarray(Image.open(f"{ev}/X04-glow-{n}.png").convert("L")).astype(np.float32)
    h=a.shape[0]; band=a[int(h*0.25):int(h*0.60)]
    return float(((band>4)&(band<70)).sum())
f,f2,s,o=halo("full"),halo("full2"),halo("simplified"),halo("off")
noise=abs(f-f2)
print(f"halo pixels: full={f:.0f} full2={f2:.0f} simplified={s:.0f} off={o:.0f} noise={noise:.0f}")
assert f > s + 3*noise and s > o + 3*noise and f > 1.2*o, ("glow policy not visible on the real face", f, s, o, noise)
PY
cmd set_mood '{"mood":"neutral"}' >/dev/null
cmd set_thermal '{"state":"clear","idle":false}' >/dev/null

# 3. Serious: chip + dimming + levers on a real two-turn conversation
cmd set_thermal '{"state":"serious","idle":true}' | J 'assert r["brightnessDimmed"] is True, r'
sleep 3; panel serious_dimmed >/dev/null
python3 -I -c "
b,d=$(nits baseline_0.8),$(nits serious_dimmed)
bn,dn=$(nits baseline_0.8 milliNits),$(nits serious_dimmed milliNits)
assert d < b*0.7, ('panel level did not dim (independent readback)', b, d)
assert dn < bn*0.5, ('panel milliNits did not dim (independent readback)', bn, dn)
print('panel level baseline',b,'serious',d,'| milliNits baseline',bn,'serious',dn)"
cmd get_thermal >/dev/null; $D state | J 'assert r["thermal"]["chipMounted"] is True and r["ui"]["screen"]=="face", ("thermal chip not on the real face screen", r["thermal"], r["ui"])'
$D shot X04-serious >/dev/null; cp build/evidence/X04-serious.png "$EV/X04-serious.png"
cmd set_thermal '{"state":"critical"}' >/dev/null; sleep 3; panel critical_dimmed >/dev/null
python3 -I -c "
b,d=$(nits baseline_0.8),$(nits critical_dimmed)
bn,dn=$(nits baseline_0.8 milliNits),$(nits critical_dimmed milliNits)
s=$(nits serious_dimmed)
assert d < b*0.5 and d < s, ('panel not dimmer at critical (independent readback)', b, s, d)
assert dn < bn*0.35, ('panel milliNits not dimmer at critical (independent readback)', bn, dn)"
$D state | J 'assert r["thermal"]["chipMounted"] is True, r["thermal"]'
$D shot X04-critical >/dev/null; cp build/evidence/X04-critical.png "$EV/X04-critical.png"
cmd set_thermal '{"state":"serious"}' >/dev/null
cmd inject_transcript '{"text":"Tell me three short facts about the moon."}' >/dev/null
cmd wait_turn '{"timeout":150}' 180 >/dev/null
cmd set_thermal '{"state":"critical"}' >/dev/null   # 4 s cooldown: still active when the next utterance arrives (Mac round trips are slow)
cmd inject_transcript '{"text":"Now tell me three short facts about Mars."}' >/dev/null
cmd wait_turn '{"timeout":150}' 180 >/dev/null
cmd set_thermal '{"state":"serious"}' >/dev/null
cmd set_thermal '{"idle":true}' | J 'assert r["brightnessDimmed"] is True, "face idle again -> dimmed"'

# 4. Idle listening with the VAD gate: the STT must run on < 25% of chunks (mic on, room quiet)
cmd reset_vad_stats '{}' >/dev/null
# injected turns leave the pipeline in .listening without the real mic: stop that first, then start the real STT
PS=$($D state | J 'print(r["pipeline"]["state"])')
[ "$PS" = "listening" ] && { mic; sleep 1; }
mic
sleep 25
$D state > "$EV/X04-state-idle-listening.json"
python3 -I - <<PY
import json
st=json.load(open("$EV/X04-state-idle-listening.json"))["result"]["stt"]
print("stt", st)
assert st["listening"] and st["vadGateEnabled"], st
assert st["gatedChunks"] >= 40, st
assert st["dutyCycle"] < 0.25, st
PY
mic
cmd wait_turn '{"timeout":30}' 60 >/dev/null || true

# 4b. A real spoken utterance through the LIVE gate: macOS `say` audio is injected into the STT input stream at
# real-time pace with the gate forced on. The gate must open (reset + pre-roll), Parakeet must reach an EOU with
# the right text, and the turn must complete. Also records that the gate is applied only while aecActive.
UTT=$(scripts/make-utterance.sh "What is the capital of France" --gap-ms 1500 --out build/utterances/x04-gate-speech.aiff)
$D put "$UTT" Documents/x04-gate-speech.aiff >/dev/null || fail "could not copy the utterance to the device"
cmd set_thermal '{"state":"clear","idle":false,"vadGate":true}' >/dev/null
PS=$($D state | J 'print(r["pipeline"]["state"])')
[ "$PS" = "listening" ] && { mic; sleep 1; }
cmd reset_vad_stats '{}' >/dev/null
cmd inject_audio '{"path":"x04-gate-speech.aiff"}' 120 >/dev/null
sleep 3
$D state > build/evidence/x04-gate-speech-state.json
cmd wait_turn '{"timeout":150}' 180 >/dev/null
$D state > build/evidence/x04-gate-speech-state2.json
python3 -I - "$EV" <<PY
import json,sys
ev=sys.argv[1]
st=json.load(open("$ROOT/build/evidence/x04-gate-speech-state.json"))["result"]
st2=json.load(open("$ROOT/build/evidence/x04-gate-speech-state2.json"))["result"]
stt=st["stt"]
print("gate stats during speech", stt)
assert stt["vadGateEnabled"] and stt["aecActive"], stt
assert stt["gateOpens"] >= 1 and stt["gatedProcessed"] >= 1, ("gate never opened on real speech", stt)
assert stt["dutyCycle"] < 0.9, stt
hist=st2["pipeline"]["history"]
users=[h["text"] for h in hist if h["role"]=="user"]
assert any("france" in u.lower() for u in users), ("EOU text missing the spoken words", users)
json.dump({"stt": stt, "userTurns": users, "lastAssistant": st2["pipeline"]["lastAssistant"]}, open(ev+"/X04-gate-speech.json","w"), indent=1)
print("gated speech -> EOU text:", [u for u in users if "france" in u.lower()])
PY
cmd set_thermal '{"vadGate":null}' >/dev/null

# 5. Clear, governor off, then back; nctx never changed
cmd set_thermal '{"state":"clear"}' >/dev/null
cmd set_thermal '{"enabled":false}' | J 'assert r["state"]=="nominal" and r["faceFPS"]==60 and r["brightnessDimmed"] is False'
cmd set_thermal '{"enabled":true,"idle":false}' >/dev/null
cmd get_thermal | J 'assert r["nctx"]=='$NCTX0', ("nctx changed", r["nctx"]); json.dump(r, open("'$EV'/X04-final.json","w"), indent=1)'

# 6. Log proof: [thermal] lines and the lever logs from this launch
$D logpull x04-logs >/dev/null
LOG=$(ls -t build/evidence/x04-logs/*.log | head -1)
grep -E "\[thermal\]|\[fps\]|\[stt\] vad|\[stt\] eou|\[turn\]|llm.gen\] done|speak start" "$LOG" > "$EV/X04-thermal.log"
for pat in "\[thermal\] state=serious fps=20 nctx=$NCTX0" "\[thermal\] state=critical fps=15 nctx=$NCTX0" "\[thermal\] llm turn maxTokens=96 threads=1" \
           "\[thermal\] tts held" "\[thermal\] cooldown ms=" "\[thermal\] llm turn maxTokens=48 threads=1" "\[thermal\] brightness dim=0.35 saved=0.8" "\[thermal\] brightness restored=" "\[stt\] vad gate on" "\[stt\] vad open preroll=" "\[stt\] eou text=.*[Ff]rance" "\[fps\] renderHz="; do
  grep -qE "$pat" "$EV/X04-thermal.log" || fail "log line missing: $pat"
done
# TTS never overlapped the LLM at serious: the first 'speak start' after a held line comes after 'llm.gen] done'
python3 -I - "$EV/X04-thermal.log" <<'PY'
import re,sys
lines=open(sys.argv[1]).read().splitlines()
held=False; done_seen=False; checked=0
for l in lines:
    if "tts held" in l: held=True; done_seen=False
    elif "llm.gen] done" in l and held: done_seen=True
    elif "speak start" in l and held:
        assert done_seen, "TTS started before the LLM finished while held: "+l
        held=False; checked+=1
assert checked>=2, checked
print("serialization verified for", checked, "turns")
PY

# 5b. Stale dim: dim, kill the process while dimmed (as a crash would), relaunch: the next launch restores the user's brightness
cmd set_thermal '{"state":"clear","idle":false}' >/dev/null
cmd set_thermal '{"userBrightness":0.8}' >/dev/null
sleep 2
cmd get_thermal | J 'assert abs(r["screenBrightness"]-0.8)<0.02, r["screenBrightness"]'
panel pre_kill_0.8 >/dev/null     # un-dimmed reference taken right before the dim/kill cycle (brackets ambient-light drift)
cmd set_thermal '{"state":"serious","idle":true}' | J 'assert r["brightnessDimmed"] is True, r'
sleep 2   # UIScreen.brightness reads back the new value after a short ramp
cmd get_thermal | J 'assert r["screenBrightness"] < 0.4, ("screen not dimmed", r["screenBrightness"])'
$D shot X04-dimmed-before-kill >/dev/null; cp build/evidence/X04-dimmed-before-kill.png "$EV/X04-dimmed-before-kill.png"
$D terminate >/dev/null; sleep 2
$D launch >/dev/null
cmd wait_ready '{}' 180 >/dev/null
cmd get_thermal | J 'assert r["staleRecovered"] is not None and abs(r["staleRecovered"]-0.8)<0.02, r["staleRecovered"]'
# the screen must SETTLE at the user brightness: poll (a launch-time write can be lost, so it is re-applied until read back)
for i in $(seq 1 40); do
  B=$(cmd get_thermal | J 'print(r["screenBrightness"], r["brightnessDimmed"])'); echo "brightness poll $i: $B"
  python3 -I -c "import sys; b,d='$B'.split(); sys.exit(0 if abs(float(b)-0.8)<0.02 and d=='False' else 1)" && break
  [ "$i" = 40 ] && fail "screen brightness never settled at 0.8: $B"
  sleep 0.5
done
sleep 3; panel stale_recovered >/dev/null
python3 -I -c "
b,r=$(nits pre_kill_0.8),$(nits stale_recovered)
bn,rn=$(nits pre_kill_0.8 milliNits),$(nits stale_recovered milliNits)
print('panel level pre-kill',b,'after stale recovery',r,'| milliNits',bn,rn)
assert abs(r-b) <= b*0.05, ('panel level did not return to the user brightness after stale recovery (independent readback)', b, r)
assert abs(rn-bn) <= bn*0.08, ('panel milliNits did not return to the user brightness after stale recovery (independent readback)', bn, rn)"
cmd get_thermal | J 'json.dump(r, open("'$EV'/X04-stale-recovered.json","w"), indent=1); assert abs(r["screenBrightness"]-0.8)<0.02 and r["brightnessDimmed"] is False, r'
$D shot X04-stale-recovered >/dev/null; cp build/evidence/X04-stale-recovered.png "$EV/X04-stale-recovered.png"
$D logpull x04-logs2 >/dev/null
LOG2=$(ls -t build/evidence/x04-logs2/*.log | head -1)
grep -E "\[thermal\] brightness (recovered_stale=|stale settled=)" "$LOG2" >> "$EV/X04-thermal.log" || fail "log line missing: recovered_stale in relaunch log"
grep -q "brightness stale settled=" "$EV/X04-thermal.log" || fail "log line missing: stale settled"
echo "X04 PASS"
