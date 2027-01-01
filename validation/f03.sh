#!/usr/bin/env bash
# F03 validation: FaceController. Every phase shows its pose in face_state (idle/listening/thinking/speaking/
# interrupted, then sleepy after face.sleepAfterSec of quiet), the interrupted phase returns to listening within
# 400 ms, the four reactions fire as envelopes, a surprised mood fires a double-take on its own, the F02 table
# holds in face_state.target, and mood transitions on the live clock settle monotonically within the mood's settleMs.
# covers: Volocal/Face Volocal/Debug/HarnessCommandsFace.swift Volocal/App/FaceHomeView.swift VolocalTests/FaceControllerTests.swift
# target: sim
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/F03"; mkdir -p "$EV"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
lg() { local f; f="$($D logs app | tail -1)"; [ -f "$f" ] && cat "$f"; }
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
for i in 1 2 3 4 5 6 7 8 9 10; do $D cmd face_state '{}' 10 > "$EV/00-ready.json" 2>&1 && grep -q '"phase"' "$EV/00-ready.json" && break; sleep 3; done
c 00-settings set_setting '{"key":"face.sleepAfterSec","value":"off"}'
c 00-calm set_mood '{"mood":"neutral"}'; sleep 1.5

# F02 table (gaps row 35): angry at intensity 3 is the scaled F02 pose (lidTilt/browAngle clamp at 1, anger mark 1, tint green ~0).
c 01-angry set_mood '{"mood":"angry","intensity":3}'; sleep 1.2
c 01-angry-state face_state '{}'
ck "$EV/01-angry-state.json" 'r["mood"]=="angry" and r["intensity"]==3 and abs(r["target"]["lidTilt"]-1)<1e-3 and abs(r["target"]["browAngle"]-1)<1e-3 and abs(r["target"]["angerMark"]-1)<1e-3 and r["target"]["tintG"]<0.05 and abs(r["target"]["glow"]-1.325)<0.01 and abs(r["target"]["browY"]+0.87)<0.01' "face_state.target matches the F02 angry/3 pose"
ck "$EV/01-angry-state.json" 'abs(r["current"]["lidTilt"]-r["layeredTarget"]["lidTilt"])<0.03' "the live face reaches that pose"
c 01-reset set_mood '{"mood":"neutral"}'

# Phases: set_phase -> face_state after the pose has had time to form.
ph() { c "02-set-$1" set_phase "{\"phase\":\"$1\",\"hold\":${2:-6}}"; sleep "${3:-1.2}"; c "F03-$1" face_state '{}'; cp "$EV/F03-$1.json" "$EV/F03-$1.state.json"; }
ph idle 6 1.0
ck "$EV/F03-idle.json" 'r["phase"]=="idle" and abs(r["current"]["gazeY"])<0.05 and r["current"]["eyeH"]<1.02' "idle: neutral pose"
ph listening
ck "$EV/F03-listening.json" 'r["phase"]=="listening" and r["current"]["eyeH"]>1.05 and abs(r["current"]["gazeX"])<0.05' "listening: eyes wider, gaze centred"
ph thinking
# Since L3 the thinking pose is a look chosen per utterance (ThinkingExpression), held at the wait's weight: the face reaches the look's pose, and the
# looks that look up clearly (pondering, amusedRecall) have their gaze above the centre line.
ck "$EV/F03-thinking.json" 'r["phase"]=="thinking" and r["thinking"]["expression"] in ("pondering","curious","amusedRecall","concerned","focused") and r["thinking"]["weight"]>0 and abs(r["current"]["gazeY"]-r["layeredTarget"]["gazeY"])<0.05 and abs(r["current"]["gazeX"]-r["layeredTarget"]["gazeX"])<0.05 and (r["current"]["gazeY"]<-0.1 if r["thinking"]["expression"] in ("pondering","amusedRecall") else True)' "thinking: the chosen look's pose is held (looks that look up have gazeY<0)"
ph speaking
ck "$EV/F03-speaking.json" 'r["phase"]=="speaking" and abs(r["current"]["gazeY"])<0.05' "speaking: gaze centred"

# Interrupted: one fast blink then back to listening within 400 ms.
c 03-interrupted set_phase '{"phase":"interrupted","hold":6,"afterMs":60}'
cp "$EV/03-interrupted.json" "$EV/F03-interrupted.json"
ck "$EV/F03-interrupted.json" 'r["after"]["phase"]=="interrupted"' "interrupted: phase shown 60 ms after the cut"
sleep 0.4
c 03-after face_state '{}'
ck "$EV/03-after.json" 'r["phase"]=="listening"' "interrupted returns to listening within 400 ms"
lg > "$EV/03-logs.txt" 2>&1 || true
grep -E "\[face\] interrupted->listening ms=" "$EV/03-logs.txt" | tail -1 | tee "$EV/03-interrupted-ms.txt"
python3 -I - "$EV/03-interrupted-ms.txt" <<'PY' || fail=1
import re,sys
m=re.search(r"ms=(\d+)", open(sys.argv[1]).read())
ok=bool(m) and int(m.group(1))<=400
print(("PASS " if ok else "FAIL ")+"[face] interrupted->listening ms<=400"); sys.exit(0 if ok else 1)
PY
grep -E "\[face\] phase=.*->" "$EV/03-logs.txt" | tail -3

# Reactions: face_state before, trigger, face_state ~100 ms later (envelope active, affected params changed).
c 04-calm set_phase '{"phase":"idle","hold":60}'; c 04-neutral set_mood '{"mood":"neutral"}'; sleep 1.5
for r in blink doubleTake wince nod; do
  c "F03-react-$r" trigger_reaction "{\"name\":\"$r\",\"afterMs\":100}"
  python3 -I - "$EV/F03-react-$r.json" "$r" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); d=d.get("result",d); n=sys.argv[2]
b=d["before"]; a=d["after"]
act=[x for x in a["reactions"] if x["name"]==n]
chg=max(abs(a["output"][k]-b["current"][k]) for k in ("upperLid","eyeH","gazeY","browY","mouthCurve","pupil","lowerLid"))
ok=bool(act) and act[0]["amp"]>0 and chg>0.03
print(("PASS " if ok else "FAIL ")+f"reaction {n}: envelope active={act}, max param change {chg:.3f}"); sys.exit(0 if ok else 1)
PY
  sleep 0.7
done
# Natural event: a surprised mood fires a double-take by itself.
c F03-react-natural set_mood '{"mood":"surprised","intensity":2,"afterMs":100}'
ck "$EV/F03-react-natural.json" 'any(x["name"]=="doubleTake" for x in r["after"]["reactions"])' "set_mood surprised fires a double-take"
c 05-reset set_mood '{"mood":"neutral"}'; sleep 1

# Transitions on the live clock: fast (surprised), slow (sad), extra-bearing (love).
for m in surprised sad love; do
  $D cmd record_state '{"seconds":1.4,"intervalMs":16,"keys":["face.current.eyeH","face.current.upperLid","face.current.lidTilt","face.current.browY","face.current.browAngle","face.current.mouthCurve","face.current.glow","face.current.tintG","face.current.hearts"]}' 20 > "$EV/F03-transition-$m.json" 2>&1 &
  rp=$!; sleep 0.4
  c "06-$m-set" set_mood "{\"mood\":\"$m\",\"intensity\":3}"
  wait $rp
  c "06-$m-state" face_state '{}'
  python3 -I - "$EV/F03-transition-$m.json" "$EV/06-$m-set.json" "$EV/06-$m-state.json" "$m" <<'PY' || fail=1
import json,sys
rec=json.load(open(sys.argv[1])); rec=rec.get("result",rec)
at=json.load(open(sys.argv[2])); at=at.get("result",at)["atMs"]
st=json.load(open(sys.argv[3])); st=st.get("result",st)
settle=st["settleMs"]; name=sys.argv[4]
smp=rec["samples"] if "samples" in rec else rec.get("series",[])
keys=list(smp[0]["values"].keys())
pre=[s for s in smp if s["monoMs"]<=at]; post=[s for s in smp if s["monoMs"]>at]
best=None
for k in keys:
    base=pre[-1]["values"][k]; fin=post[-1]["values"][k]
    if best is None or abs(fin-base)>abs(best[2]-best[1]): best=(k,base,fin)
k,base,fin=best; delta=fin-base
ok=abs(delta)>0.1 and len(post)>=20
fr=[(s["monoMs"]-at,(s["values"][k]-base)/delta) for s in post]
mono=all(b[1]>=a[1]-0.02 for a,b in zip(fr,fr[1:]))
over=max(f for _,f in fr)<=1.05
t95=next((t for t,f in fr if f>=0.95),None)
grad=fr[0][1]<0.8   # a snap would be 1.0; a stalled frame (dt capped at 0.1 s) can legitimately cover ~60%
ok=ok and mono and over and t95 is not None and t95<=settle+60 and grad
print(("PASS " if ok else "FAIL ")+f"{name}: param {k} delta {delta:.2f}, first sample at +{fr[0][0]:.0f} ms frac {fr[0][1]:.2f}, 95% at {t95} ms (settleMs {settle}), monotonic={mono}, overshoot<=5%={over}")
sys.exit(0 if ok else 1)
PY
  c "06-$m-reset" set_mood '{"mood":"neutral"}'; sleep 1
done

# Sleepy: after face.sleepAfterSec of quiet the lids droop, Zzz shows; any activity wakes it.
c 07-hold set_phase '{"phase":"idle","hold":0.1}'; sleep 0.5
c 07-sleep-after set_setting '{"key":"face.sleepAfterSec","value":5}'
sleep 9
c F03-sleepy face_state '{}'
ck "$EV/F03-sleepy.json" 'r["phase"]=="sleepy" and r["current"]["upperLid"]>0.4 and r["extras"]["zzz"]>0' "sleepy after 5 s quiet: upperLid>0.4, extras.zzz>0"
c 07-wake set_mood '{"mood":"happy","intensity":2}'; sleep 0.5
c 07-woke face_state '{}'
ck "$EV/07-woke.json" 'r["phase"]!="sleepy"' "activity wakes the face"
c 07-off set_setting '{"key":"face.sleepAfterSec","value":120}'
c 07-reset set_mood '{"mood":"neutral"}'

lg > "$EV/F03-logs.txt" 2>&1 || true
grep -E "\[face\] blink dt=" "$EV/F03-logs.txt" | tail -3
grep -E "\[face\] phase=idle->" "$EV/F03-logs.txt" | tail -2
exit $fail
