#!/usr/bin/env bash
# C02 (context plan 4.4, 4.6): one full-size compaction step on the iPhone, one model per invocation. The window is seeded at the automatic size up to the
# trigger (about 28,000 tokens on Qwen3.5, read once by the prewarm), the trigger of 4.4 is reached by real turns, the build is made and swapped. It records
# B, k, the build time, the footprint with the build in place, and the first-word delay of a spoken turn before, during and after the step.
# Usage: validation/c02-full.sh <model key>
# per-model: python3 scripts/c02-model.py --list c02-full
# Two parts per model, one after the other on the app as the first left it (each under the derived limit, scripts/c02-model.py --times; the window is
# never shrunk): `<key>+fill` (spoken turns for `v` and `b`, the window filled to a few exchanges short of the trigger and read once by the prewarm;
# leaves the model, the window and the settings it changed for the next part) and `<key>+step` (verifies what fill left, then the trigger, the build, the
# swap and the spoken turns before, during and after). The install is c01@0-install's.
# covers: Volocal/LLM/ContextBudget.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/LlamaContext+Jobs.swift Volocal/LLM/BackgroundWork.swift Volocal/LLM/LocalLlamaProvider.swift
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/ContextInitParams.swift Volocal/LLM/ContextSizing.swift Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Debug/HarnessCommandsBackground.swift Volocal/Debug/HarnessCommandsContext.swift Volocal/Resources/context-calibration.json
# covers: scripts/c01-install-check.sh scripts/c01-model.py scripts/c01-lib.sh scripts/c02-model.py scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C02/<key>-full-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C02"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
# `SECTION` is this script's part: c01_resolve below sets its own `PART` (the C01 part of the model), which is another thing and used to overwrite this one.
RAW="${1:-}"; SECTION=${RAW##*+}
case "$SECTION" in fill|step) ;; *) echo "usage: $0 <model key>+fill|+step"; exit 2 ;; esac
c01_resolve "${RAW%%+*}"
KEY="$RAW"
STATE="$ROOT/build/c02-full"; mkdir -p "$STATE"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
FKEY="$BASEKEY"
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$KEY-full-$n.json" 2>&1; }
j() { python3 -I - "$EV/$KEY-full-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}

python3 -I - "$BASEKEY" <<'PY' || { echo "FAIL $KEY has no proven build mechanism in Volocal/Resources/context-calibration.json: run C01 for it first"; exit 1; }
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
sys.exit(0 if m.get("mechanism") in (1,2,3) else 1)
PY
# The build and its bundled C01 calibration are installed by c01@0-install; this check fails unless the phone still runs that build and the calibration in the tree is the one bundled in it ("reinstall").
. scripts/c01-install-check.sh
c01_require_install calibration
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
if [ $SECTION = step ]; then
  # What `fill` left: the settings it saved (the phone now holds the run's), the model at the automatic size, the filled window.
  [ -f "$STATE/pending" ] && [ -f "$STATE/orig.env" ] || { echo "FAIL $KEY needs ${KEY%+step}+fill to have run just before it"; exit 1; }
  PARSED="$(cat "$STATE/orig.env")"
  rm -f "$STATE/pending"
else
c settings0 get_settings; c saving0 timeline_saving '{}'; c cfg0 llm_config '{}'
PARSED="$(python3 -I - "$EV/$KEY-full-settings0.json" "$EV/$KEY-full-saving0.json" "$EV/$KEY-full-cfg0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,cf,f=s(sys.argv[1]),s(sys.argv[2]),s(sys.argv[3]),sys.argv[4]
print("MODE0=%s SAVING0=%s CAM0=%s CTX0='%s' TOK0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"], json.dumps(st.get("ctxByModelID",{}).get(f)), cf["maxTokens"]))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
echo "$PARSED" > "$STATE/orig.env"
fi
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  # `fill` that passed leaves the app as it is for `step`; anything else puts the phone back.
  if [ $SECTION = fill ] && [ $rc = 0 ]; then touch "$STATE/pending"; echo "left filled for the +step part"; exit 0; fi
  rm -f "$STATE/pending"
  $D cmd side_build_cancel >/dev/null 2>&1
  $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd llm_config "{\"maxTokens\":$TOK0}" >/dev/null 2>&1
    $D cmd timeline_saving "{\"on\":$SAVING0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":$CTX0}" >/dev/null 2>&1
    $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-full-restore-select.json" 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1

if [ $SECTION = fill ]; then
# The automatic size: no user value for the model.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd timeline_saving '{"on":false}' >/dev/null
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
# The saved conversation of earlier runs is erased: its notes would be written by the background jobs, one after another, ahead of the prewarm this part waits for.
$D cmd timeline_erase '{}' >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":64}'
$D cmd reset_chat >/dev/null
c s0 bg_state
echo "== full-size step, fill ($BASEKEY)"
ck "$EV/$KEY-full-s0.json" 'r["mechanism"] is not None' "the model loaded at the automatic size ($(j s0 'r["nCtx"]')) with a proven mechanism: $(j s0 'r["mechanismLabel"]')"
else
c s0 bg_state
echo "== full-size step, step ($BASEKEY)"
ck "$EV/$KEY-full-s0.json" 'r["mechanism"] is not None and r["model"]=="'"$FILE"'" and r["historyMessages"]>=int("'"$(python3 -I -c "import json;print(json.load(open('$STATE/fill.json'))['messages'])")"'") and r["lanes"]["live"]>0' "the model and the window fill left are still there ($(j s0 'r["historyMessages"]') messages, $(j s0 'r["lanes"]["live"]') tokens resident)"
fi

Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence." "What about the number four, in one short sentence?" "And the number five, in one short sentence." "Last one, the number six, in one short sentence.")
for i in $([ $SECTION = fill ] && echo "0 1" || echo "2 3 4"); do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c02f-q$i.aiff)" --destination Documents/c02f-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done

if [ $SECTION = fill ]; then
# Two spoken turns measure `v` and `b`; then the window is filled by exchanges up to a few short of the trigger, and read once by the prewarm.
c sp0 bg_turn '{"audio":"c02f-q0.aiff","limitS":300}' 320
c sp1 bg_turn '{"audio":"c02f-q1.aiff","limitS":300}' 320
c w0 bg_wait '{"for":"prewarm","timeout":240}' 260
ck "$EV/$KEY-full-w0.json" 'r["reached"]' "the prewarm of the spoken turns finished in the break"
c fill bg_fill '{"margin":3,"messageTokens":90}' 60
ck "$EV/$KEY-full-fill.json" 'r.get("added",0)>0 or r.get("alreadyDue")' "the window was filled to $(j fill 'r.get("added")') exchanges short of the trigger"
# The window is read once, by the first turn after the fill (the prewarm reads only the newest exchange, never the window: 4.4, bounded read); then the prewarm
# of that turn finishes and the state is left for `+step`.
c read timeline_turn '{"text":"Say one short sentence about the colour blue.","timeout":400}' 420
ck "$EV/$KEY-full-read.json" 'r["prefix"]["total"]-r["prefix"]["reused"]>=0.5*r["prefix"]["total"]' "the first turn after the fill read the window: $(j read 'r["prefix"]["total"]-r["prefix"]["reused"]') of its $(j read 'r["prefix"]["total"]') tokens, in a first token of $(j read 'round(r["firstTokenMs"])') ms"
c w1 bg_wait '{"for":"prewarm","timeout":120}' 140
ck "$EV/$KEY-full-w1.json" 'r["reached"]' "the prewarm of that turn finished in the break"
c st0 bg_state
python3 -I -c "import json;d=json.load(open('$EV/$KEY-full-st0.json'));r=d.get('result',d);json.dump({'messages':r['historyMessages'],'warnings':r['memoryWarnings']},open('$STATE/fill.json','w'))"
fi
if [ $SECTION = step ]; then
c step0 step_state '{}'
# Before: a spoken turn with the window full and its prompt reused.
c before bg_turn '{"audio":"c02f-q2.aiff","limitS":300}' 320
c w2 bg_wait '{"for":"prewarm","timeout":240}' 260
# The step is due by the app's own arithmetic over what it measures (4.4): `free < B + 2·k·e`, with B the resident prompt itself and k from the measured
# read speed and break. B grows with the window and k moves with the measured break, so the crossing point is not a number to compute beforehand: before
# every turn `bg_fill` asks the app's budget for it, after each batch of exchanges, and appends up to it. The turn that crosses it makes the app start the step
# itself, which is read from the app's state (a step in progress), never from a formula of the script's.
c sw0 bg_state; SW0="$(j sw0 'r["swaps"]+r["inPlaceRewrites"]')"
REACHED=0
for i in 1 2 3 4 5 6 7 8; do
  c "fill$i" bg_fill '{"margin":1,"messageTokens":90}' 120
  c "t$i" timeline_turn "{\"text\":\"Tell me a small thing about the number $((i+6)), in one short sentence.\",\"timeout\":300}" 320
  c "wt$i" bg_wait '{"for":"step","timeout":30}' 50   # read while the step runs: the prewarm lasts as long as the build
  c st1 bg_state
  [ "$(j st1 'r["stepInProgress"] or r["swaps"]+r["inPlaceRewrites"]>'"$SW0")" = true ] && { REACHED=1; break; }
done
ck "$EV/$KEY-full-st1.json" 'r["stepInProgress"] and r["plan"]["due"]' "the app started the step: free < threshold by its own arithmetic (B $(j st1 'r["plan"]["build"]'), k $(j st1 'r["plan"]["k"]'), threshold $(j st1 'round(r["plan"]["threshold"])'), after $i turn(s))"
[ $fail = 0 ] || exit 1   # nothing below can pass without the step in progress: stop here, not after the waits that follow
c w3 bg_wait '{"for":"build","timeout":120}' 140
c during bg_turn '{"audio":"c02f-q3.aiff","limitS":300}' 320
c w4 bg_wait "{\"for\":\"swap\",\"after\":$SW0,\"timeout\":400}" 420
ck "$EV/$KEY-full-w4.json" 'r["reached"]' "the build was swapped in the breaks"
c st2 bg_state
c w5 bg_wait '{"for":"prewarm","timeout":240}' 260
c st2b bg_state
c after bg_turn '{"audio":"c02f-q4.aiff","limitS":300}' 320
c st3 bg_state
python3 -I - "$EV" "$KEY" "$STATE/fill.json" <<'PY' || fail=1
import json,sys
ev,key=sys.argv[1:3]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-full-{n}.json")))
due,st2,st2b,st3=ld("st1"),ld("st2"),ld("st2b"),ld("st3")
before,during,after=ld("before"),ld("during"),ld("after")
ok=True
def gate(name,c,detail=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+name+(" "+detail if detail else ""))
lb=st2.get("lastBuild") or {}
gate("the step is in the evidence: B, k, build time, footprint with the build in place",st2["lastSwap"]["entries"]>0 and lb.get("readMs",0)>0 and lb.get("footprintMB",0)>0,
     "B=%s k=%s cells read=%s in %.1f s, footprint %.0f MB with the build, swap %.1f ms (%s)"%(due["plan"]["build"],due["plan"]["k"],lb.get("cellsRead"),lb.get("readMs",0)/1000,lb.get("footprintMB",0),st2["lastSwap"]["ms"],st2["lastSwap"]["way"]))
gate("no memory warning during the step",st3["memoryWarnings"]==json.load(open(sys.argv[3]))["warnings"],"warnings %s"%st3["memoryWarnings"])
gate("first-word delay measured before, during and after the step",all(t["firstAudioMs"]>0 and t["firstTokenMs"]>0 for t in (before,during,after)),
     "first token/audio ms: before %.0f/%.0f, during %.0f/%.0f, after %.0f/%.0f"%(before["firstTokenMs"],before["firstAudioMs"],during["firstTokenMs"],during["firstAudioMs"],after["firstTokenMs"],after["firstAudioMs"]))
gate("the turn after the swap read only its new message",after["reused"]>=st2b["lastSwap"]["entries"]-1,"reused %s of %s (swapped prompt %s)"%(after["reused"],after["promptTokens"],st2b["lastSwap"]["entries"]))
gate("no audio underruns on the turns around the step",all(t["underruns"]==0 for t in (before,during,after)),"%s"%[t["underruns"] for t in (before,during,after)])
gate("no turn exceeded the window",all(t["promptTokens"]<=st3["nCtx"] for t in (before,during,after)))
sys.exit(0 if ok else 1)
PY
fi
exit $fail
