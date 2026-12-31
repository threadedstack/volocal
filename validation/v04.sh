#!/usr/bin/env bash
# covers: Volocal/Tools Volocal/LLM/LlamaContext.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LLMRouter.swift Volocal/LLM/ChatTemplates.swift
# covers: Volocal/Persona/PromptComposer.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsTools.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift VolocalTests/Resources/tool-phrases.json
# serial-audio
# V04d on-device validation (iPhone): the local model's own native tool calling and `look`.
#   (a) decisions    the model's first-position choice on tool-phrases.json: core 12/12, held-out >= 90%, <= 1 false look   -> V04-decisions.json
#   (b) cost         added time to first token on non-visual turns with `look` offered vs not offered (<= 150 ms)           -> V04-cost.json
#   (c) mood         tool turns where no tool is called: every reply starts with a valid mood tag                          -> V04-mood.json
#   (d) look         red-circle fixture + "what color is the thing I'm holding?" -> `[tool] look`, spoken reply has "red";
#                    follow-up "and what shape was it?" -> "circle" (tool history kept)                                     -> V04-turn.log
#   (e) real sensor  "what do you see?" -> `[tool] look source=camera`, a reply with image tokens                           -> V04-realcam.json
#   (f) arguments    echo_args round trip exact (string with spaces, int, multi-line code body with brackets); two calls
#                    (par_a + par_b) requested in one step; slow_echo -> timeout                                            -> V04-args.json
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/V04/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
EV="$ROOT/docs/ai/evidence/V04"; mkdir -p "$EV" build/evidence build/utterances
MMPROJ=mmproj-Qwen_Qwen3.5-2B-f16.gguf
MMPROJ_SHA=044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36
MMPROJ_LOCAL="${VOLOCAL_MMPROJ:-$HOME/.cache/volocal-mac/$MMPROJ}"
PROJ_REL="models/hf/bartowski/Qwen_Qwen3.5-2B-GGUF/$MMPROJ"
fail=0
bad() { echo "FAIL: $*" >&2; fail=1; }
die() { echo "FAIL: $*" >&2; exit 1; }
cleanup() { $D cmd idle_hold '{"jobs":[]}' >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1; $D cmd tool_debug '{"look":false,"echo":false,"par":false,"slow":false}' >/dev/null 2>&1; }
trap cleanup EXIT

# ck <file> <python expression over r (the command result)> <description>
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
a=lambda t: (t or "").lower()
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }

$D deploy > "$EV/deploy.log" 2>&1 || die "deploy"
c 00-ready wait_ready '{"timeout":240}' 260
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
c 00-model select_model "{\"id\":\"$DEF\"}" 240   # the decisions are calibrated for Volocal v5
c 00-ready2 wait_ready '{"timeout":240}' 260
$D cmd set_setting '{"key":"debug.moodPrefill","value":true}' > /dev/null   # the production setting: p01 leaves it off in the persisted settings
ck "$EV/00-ready.json" 'True' "app ready"
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd idle_hold '{"jobs":["prewarm","build-read","notes","topics","embedding","rollup"]}' >/dev/null   # no note is in the prompt (the decisions are calibrated on the prompt without a memory block) and no idle job runs between the timed passes (tool_pass is not speech, so nothing stops them)
$D cmd timeline_erase '{}' >/dev/null

# --- the projector (V01's download puts it in place; the check pushes it when absent) and the fixtures
for f in red-circle blue-square; do $D put "VolocalTests/Resources/vision/$f.png" "Documents/harness/vision/$f.png" > /dev/null; done
if ! $D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/V04-vision.json" 2>&1; then
  [ -f "$MMPROJ_LOCAL" ] || curl -fL --retry 3 -o "$MMPROJ_LOCAL" "https://huggingface.co/bartowski/Qwen_Qwen3.5-2B-GGUF/resolve/main/$MMPROJ"
  [ "$(shasum -a 256 "$MMPROJ_LOCAL" | cut -d' ' -f1)" = "$MMPROJ_SHA" ] || die "projector sha256 mismatch"
  $D put "$MMPROJ_LOCAL" "Documents/$PROJ_REL" > /dev/null   # under hf/<author>/<repo>/ like a download, never flat
  $D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/V04-vision.json" || die "vision_load"
fi
$D cmd tool_debug '{"look":true}' > "$EV/01-debug.json"
c 02-camera camera '{"force":true,"mode":"onRequest","position":"front"}'
ck "$EV/02-camera.json" 'r["settled"] and r["running"]' "camera session running (on request)"
$D cmd camera_source '{"files":["red-circle.png"]}' > /dev/null

# --- (b) cost (measured as the phone is; the decision work is the prompt's own prefill, so it does not depend on speed): time to first token on non-visual turns, look offered vs not offered (alternating blocks of one configuration)
python3 -I - "$EV" <<'PY' || fail=1
import json,subprocess,sys,statistics
ev=sys.argv[1]
prompts=["Tell me a short joke.","What is two plus two?","How are you today?","Name a color.","Say something nice.","What's a good name for a cat?","Say hello.","Describe rain."]
def run(tools,ps):
    ms=[]
    for i,p in enumerate(ps):
        r=subprocess.run(["scripts/device.sh","cmd","tool_pass",json.dumps({"text":p,"tools":tools,"maxTokens":8,"greedy":True}),"120"],capture_output=True,text=True)
        res=json.loads(r.stdout)["result"]
        if i>0 and res["ttftMs"]>0: ms.append(res["ttftMs"])   # the model's first token (the provider's own ttft); the first pass of a block builds its prefix
    return ms
# alternating blocks, so the phone's temperature drifts over both configurations alike
off=[]; on=[]
for blk in range(4):
    (off if blk%2==0 else on).extend(run([] if blk%2==0 else ["look"], prompts[:4] if blk<2 else prompts[4:]))
added=statistics.median(on)-statistics.median(off)
import os
json.dump({"offMs":off,"onMs":on,"medianOff":statistics.median(off),"medianOn":statistics.median(on),"addedMs":added},open(f"{ev}/V04-cost.json","w"),indent=1)
print(("PASS " if added<=150 else "FAIL ")+f"look offered adds {added:.0f} ms to the first token (<= 150)")
sys.exit(0 if added<=150 else 1)
PY

# --- (a) decisions: the model's own first-position choice, nothing generated
python3 -I - "$ROOT" "$EV" <<'PY' || fail=1
import json,subprocess,sys,statistics
root,ev=sys.argv[1:3]
d=json.load(open(f"{root}/VolocalTests/Resources/tool-phrases.json"))
def decide(items):
    rows=[]
    for i in range(0,len(items),12):
        r=subprocess.run(["scripts/device.sh","cmd","tool_decide",json.dumps({"tools":["look"],"texts":[x["text"] for x in items[i:i+12]]}),"240"],capture_output=True,text=True)
        rows+=json.loads(r.stdout)["result"]["rows"]
    return rows
def score(items):
    rows=decide(items); miss=[]; false_look=0
    for x,r in zip(items,rows):
        want=x["expect"]=="look"
        if r["call"]!=want:
            miss.append({"text":x["text"],"want":x["expect"],"top":r["top"]})
            if not want: false_look+=1
    return {"n":len(items),"correct":len(items)-len(miss),"falseLooks":false_look,"misses":miss,"medianMs":statistics.median(r["ms"] for r in rows)}
core=score(d["core"]); held=score(d["heldout"])
json.dump({"core":core,"heldout":held},open(f"{ev}/V04-decisions.json","w"),indent=1)
ok_core=core["correct"]==core["n"]; ok_held=held["correct"]/held["n"]>=0.9 and held["falseLooks"]<=1
print(("PASS " if ok_core else "FAIL ")+f"core set {core['correct']}/{core['n']}")
print(("PASS " if ok_held else "FAIL ")+f"held-out {held['correct']}/{held['n']} false looks {held['falseLooks']}")
for m in core["misses"]+held["misses"]: print("  miss:",m)
sys.exit(0 if ok_core and ok_held else 1)
PY

# --- (c) mood compliance on tool-enabled turns where no tool is called
python3 -I - "$EV" <<'PY' || fail=1
import json,subprocess,sys
ev=sys.argv[1]
prompts=["Tell me a joke.","I just got a puppy!","I'm feeling kind of down today.","What's your favourite season?","Explain how rain forms.","I can't believe I forgot my keys again.",
         "Good morning!","What is the capital of France?","I'm so tired.","That was amazing, thank you!","Count to three.","Sing me a tiny song."]
rows=[]
for p in prompts:
    r=subprocess.run(["scripts/device.sh","cmd","tool_pass",json.dumps({"text":p,"tools":["look"],"maxTokens":48,"greedy":False}),"120"],capture_output=True,text=True)
    res=json.loads(r.stdout)["result"]
    rows.append({"prompt":p,"text":res["text"][:120],"moodOK":res["moodOK"],"moodKnown":res["moodKnown"],"calls":[c["name"] for c in res["calls"]],"firstWasCall":res["pass"]["firstWasCall"]})
answered=[x for x in rows if not x["calls"]]
ok=len(answered)>=10 and all(x["moodOK"] for x in answered)
json.dump({"turns":len(rows),"answered":len(answered),"allTagged":ok,"rows":rows},open(f"{ev}/V04-mood.json","w"),indent=1)
print(("PASS " if ok else "FAIL ")+f"every reply without a call on a tool turn starts with a valid mood tag ({sum(x['moodOK'] for x in answered)}/{len(answered)} of {len(rows)} turns)")
sys.exit(0 if ok else 1)
PY

# --- one voice turn: the utterance as audio, the whole loop (call -> look -> reply)
ask() {  # ask <name> <utterance> [keep]: keeps the conversation (no reset) with `keep`
  local name="$1" text="$2"
  [ "${3:-}" = keep ] || $D cmd reset_chat >/dev/null
  $D put "$(scripts/make-utterance.sh "$text" --gap-ms 300 --out "build/utterances/v04-$name.aiff")" "Documents/v04-$name.aiff" > /dev/null || { bad "put $name"; return 1; }
  $D cmd inject_audio "{\"path\":\"v04-$name.aiff\"}" 90 > "$EV/$name-inject.json" || { bad "inject $name"; return 1; }
  $D cmd wait_turn '{"timeout":120}' 130 > "$EV/$name-turn.json" || { bad "$name: turn did not finish"; return 1; }
  $D cmd tool_state '{}' > "$EV/$name-tools.json"
  $D state > "$EV/$name-state.json"
  # the app's own log file of this launch (complete, unlike the OS log store): the lines of this turn
  local launch; launch=$(python3 -I -c "import json; print(json.load(open('$EV/$name-turn.json'))['launch'])")
  $D pull "Documents/harness/logs/$launch.log" "build/evidence/v04-$name.full" > /dev/null || { bad "$name: no app log"; return 1; }
  python3 -I - "build/evidence/v04-$name.full" "$EV/$name.log" <<'PY' || { bad "$name: no turn in the log"; return 1; }
import sys
lines=open(sys.argv[1],errors="replace").read().splitlines()
start=max(i for i,l in enumerate(lines) if "[turn] begin" in l)
open(sys.argv[2],"w").write("\n".join(lines[start:])+"\n")
PY
}
last_text() { python3 -I -c "
import json
print(json.load(open('$EV/$1-turn.json')).get('result',{}).lower() if isinstance(json.load(open('$EV/$1-turn.json')).get('result'),str) else '')"; }

# --- (d) look on the red-circle fixture, then a follow-up that needs the kept tool history
ask look "what color is the thing I'm holding?"
T=$(last_text look)
if grep -q "\[tool\] look source=fixture" "$EV/look.log" && echo "$T" | grep -q red; then echo "PASS look called through the model's own call and the reply says red: $T"; else bad "look turn: reply='$T'"; fi
ask follow "and what shape was it?" keep
T=$(last_text follow)
if echo "$T" | grep -q circle; then echo "PASS follow-up answers from the kept tool history: $T"; else bad "follow-up: reply='$T'"; fi
{ echo "== look turn"; grep -E "\[tool\]|\[vision\]|\[mood\]|\[turn\]" "$EV/look.log"; echo "== follow-up"; grep -E "\[tool\]|\[vision\]|\[turn\]" "$EV/follow.log"; } > "$EV/V04-turn.log"

# --- (e) the real sensor
c 30-camera camera '{"force":true,"mode":"onRequest","position":"front"}'
c 31-sensor camera_source '{}'
for _ in $(seq 1 15); do c 32-state camera_state '{}'; python3 -I -c "
import json,sys; d=json.load(open('$EV/32-state.json')); r=d.get('result',d); sys.exit(0 if r.get('framesPerSec',0)>=5 else 1)" && break; sleep 1; done
ask realcam "what do you see?"
python3 -I - "$EV" <<'PY' || fail=1
import json,re,sys
ev=sys.argv[1]
L=open(f"{ev}/realcam.log").read()
T=json.load(open(f"{ev}/realcam-turn.json")).get("result","")
m=re.search(r"\[vision\] prompt tokens=\d+\+(\d+)",L)
img=int(m.group(1)) if m else 0
ok="[tool] look source=camera" in L and img>0 and len(T)>0
json.dump({"calledLook":"[tool] look source=camera" in L,"imageTokens":img,"reply":T},open(f"{ev}/V04-realcam.json","w"),indent=1)
print(("PASS " if ok else "FAIL ")+f"real sensor: look source=camera, image tokens {img}, reply: {T[:100]}"); sys.exit(0 if ok else 1)
PY

# --- (f) arguments, parallel calls, timeout
$D cmd tool_debug '{"look":false,"echo":true,"par":true,"slow":true}' > /dev/null
python3 -I - "$EV" <<'PY' || fail=1
import json,subprocess,sys
ev=sys.argv[1]
def run(text,tools):
    r=subprocess.run(["scripts/device.sh","cmd","tool_pass",json.dumps({"text":text,"tools":tools,"maxTokens":200,"greedy":True}),"120"],capture_output=True,text=True)
    return json.loads(r.stdout)["result"]
def arg(call,k): return next((json.loads(a["value"]) for a in call["args"] if a["key"]==k),None)
out={}; fails=[]
body="for i in range(3):\n    print(data[i], {'k': [1, 2]})"
r=run("Call echo_args with text set to 'the quick brown fox', count set to 7, and this code as the body, exactly as written:\n"+body,["echo_args"])
call=next((c for c in r["calls"] if c["name"]=="echo_args"),None)
out["echo"]={"call":call,"callText":r["callText"],"pass":r["pass"]}
if not call: fails.append("echo_args was not called")
else:
    if arg(call,"text")!="the quick brown fox": fails.append(f"string with spaces: {arg(call,'text')!r}")
    if arg(call,"count")!=7: fails.append(f"int: {arg(call,'count')!r}")
    if (call["body"] or "").strip()!=body: fails.append(f"code body: {call['body']!r}")
r=run("Run par_a and par_b at the same time.",["par_a","par_b"])
names=[c["name"] for c in r["calls"]]
out["parallel"]={"calls":names,"callText":r["callText"]}
if sorted(names)!=["par_a","par_b"]: fails.append(f"parallel step: {names}")
json.dump({"ok":not fails,"fails":fails,**out},open(f"{ev}/V04-args.json","w"),indent=1)
print(("PASS " if not fails else "FAIL ")+"echo_args round trip exact and one step with two calls"+("" if not fails else f" {fails}"))
sys.exit(0 if not fails else 1)
PY
# the loop around it: par_a + par_b in one step, slow_echo ends `timeout`
$D cmd reset_chat >/dev/null; $D cmd tool_debug '{"par":true,"slow":false,"echo":false}' >/dev/null
$D cmd inject_transcript '{"text":"Run par_a and par_b at the same time."}' >/dev/null; $D cmd wait_turn '{"timeout":90}' 100 > "$EV/40-par-turn.json" || bad "par turn"
$D cmd tool_state '{}' > "$EV/40-par.json"
ck "$EV/40-par.json" 'any(sorted(s["calls"])==["par_a","par_b"] and all(x["kind"]=="ok" for x in s["results"]) for s in r["lastSteps"])' "par_a + par_b ran as one step and both finished"
$D cmd reset_chat >/dev/null; $D cmd tool_debug '{"par":false,"slow":true}' >/dev/null
$D cmd inject_transcript '{"text":"Call slow_echo."}' >/dev/null; $D cmd wait_turn '{"timeout":90}' 100 > "$EV/41-slow-turn.json" || bad "slow turn"
$D cmd tool_state '{}' > "$EV/41-slow.json"
ck "$EV/41-slow.json" 'any(x["name"]=="slow_echo" and x["kind"]=="timeout" for s in r["lastSteps"] for x in s["results"])' "slow_echo ended with timeout"

[ $fail = 0 ] && echo "V04 on-device validation: all steps passed" || { echo "V04 on-device validation: FAILED" >&2; exit 1; }
