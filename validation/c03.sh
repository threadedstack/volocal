#!/usr/bin/env bash
# covers: Volocal/LLM/LLMBackend.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextBudget.swift Volocal/LLM/RecallBudgetReader.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/Memory/TimelineRecorder.swift Volocal/Memory/TimelineStore.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# C03 part 2 on-device check (local path), at a small user-override size (derived from the budget, it fills in seconds): the window is what the
# budget leaves; the history in use is the room H less less than one exchange, no prompt is over n less the reply reserve, RAM holds exactly the
# window, a fact planted early is answered while the window holds it, a picture turn is counted (its measured image tokens are in h), a relaunch
# restores the newest whole exchanges that fit n and the next turn's window is H again. The automatic size (the filled window, its read, and a
# normal turn within AU03's first-audio limit) is validation/c03-full.sh: that read alone does not fit this part.
# Time: about 270 s (the last run reached the end of step 1 at 253 s of its own clock: deploy 22 s, setup and load 100 s, steps 1a to 1d 130 s).
# Evidence -> docs/ai/evidence/C03/ (files named p2-*).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
MODE=check; DROOT="$ROOT"
d() { (cd "$DROOT" && scripts/device.sh "$@"); }
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="p2-$1"; shift; d cmd "$@" > "$EV/$n.json" 2>&1; }
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print($2)" "$EV/p2-$1.json"; }
# Settings this run changes go back on every exit path.
restore() {
  [ -n "${CAMMODE:-}" ] && d cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}" > "$EV/p2-exit-camera.json" 2>&1
  # The Brain tab must be on screen for its reset control to exist (a relaunch closes Settings): without it the override stays on the phone and
  # every later check starts on a window too small for its terms.
  d cmd open_settings '{"tab":"brain"}' > "$EV/p2-exit-open.json" 2>&1
  d cmd ui_action '{"id":"brain.nctx.reset"}' > "$EV/p2-exit-nctx.json" 2>&1
  d cmd llm_config "{\"maxTokens\":${ORIGTOK:-160}}" > "$EV/p2-exit-tokens.json" 2>&1
  d cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":${ORIGRECALL:-true}}" > "$EV/p2-exit-recall.json" 2>&1
  [ -n "${PERSONA0:-}" ] && d cmd set_persona "{\"id\":\"$PERSONA0\"}" > "$EV/p2-exit-persona.json" 2>&1
  d cmd mic_isolate '{"on":false}' > "$EV/p2-exit-isolate.json" 2>&1
}
loaded() {   # <tag> <nCtx or "auto">
  for _ in $(seq 1 90); do c "$1" state '{}'; python3 -I - "$EV/p2-$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
want=r["nCtxAuto"] if sys.argv[2]=="auto" else int(sys.argv[2])
sys.exit(0 if r["nCtx"]==want and r["loadState"]=="ready" else 1)
PY
  done; echo "FAIL the model never loaded at $2"; fail=1
}
# <count> exchanges of fixed wording; exchange 0 plants the dog's name.
seedbody() {   # <exchanges> <plant 0|1>: the seed_history body
  python3 -I - "$1" "$2" <<'PY'
import json,sys
n=int(sys.argv[1]); plant=sys.argv[2]=="1"; m=[]
for i in range(n):
    if i==0 and plant:
        m.append({"role":"user","text":"My dog is called Biscuit, remember that please."}); m.append({"role":"assistant","text":"[mood:happy:2] Biscuit is a lovely name for a dog, I will remember it."})
    else:
        m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
        m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
}
seed() {   # <tag> <exchanges> <plant 0|1>
  c "$1" seed_history "$(seedbody "$2" "$3")" 120
}

d deploy > "$EV/p2-deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
mark() { echo "[phone $SECONDS s] $1"; }; mark deploy
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-tok llm_config '{}'; ORIGTOK=$(val 00-tok "r['maxTokens']")
c 00-settings get_settings '{}'; ORIGRECALL=$(val 00-settings "str(r.get('memory',{}).get('autoRecall',True)).lower()" 2>/dev/null || echo true)
c 00-persona0 state '{}'; PERSONA0=$(val 00-persona0 "r['persona']['activeID']" 2>/dev/null)
trap restore EXIT
c 00-persona set_persona '{"name":"Default"}'   # the system prompt every scenario reads is the Default persona's
c 00-llm llm_config '{"maxTokens":48,"greedy":true}'
c 00-recall set_setting '{"key":"memory.autoRecall","value":false}'   # recall is not what this check is about

# 1. A small user-override size: the window fills in seconds. It is the size the scenarios fit in, derived from the budget's own terms
# (`window_size`: n - H, plus what the scenario puts in the window), the larger of the planted-fact scenario (six exchanges and the question)
# and the picture scenario (the picture and two turns). The size is set on the Brain tab, which must be on screen for its controls to exist.
c 01-need-a window_size "{\"messages\":$(seedbody 6 1 | python3 -I -c 'import json,sys;print(json.dumps(json.load(sys.stdin)["messages"]))'),\"asks\":[\"What is my dog called?\"]}" 60
c 01-need-c window_size '{"asks":["What colour is the shape in front of you?","What colour is the shape in this picture?"],"picture":true}' 60
N=$(python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
print(max(r("01-need-a")["n"],r("01-need-c")["n"]))
PY
)
echo "override size $N (terms $(val 01-need-a "r['D']"), planted-fact scenario needs $(val 01-need-a "r['need']"), picture scenario $(val 01-need-c "r['need']"))"
c 01-open open_settings '{"tab":"brain"}'
c 01-set ui_set_text "{\"id\":\"brain.nctx.value\",\"text\":\"$N\"}"
c 01-apply ui_action '{"id":"brain.nctx.apply"}' 200
loaded 01-wait $N
# The projector loads after the reload, and the `look` tool and its system text come with it: the size is derived again with them in place.
for _ in $(seq 1 60); do c 01-vision vision_state '{}'; [ "$(val 01-vision "r['loaded']" 2>/dev/null)" = True ] && break; done
c 01-need-a2 window_size "{\"messages\":$(seedbody 6 1 | python3 -I -c 'import json,sys;print(json.dumps(json.load(sys.stdin)["messages"]))'),\"asks\":[\"What is my dog called?\"]}" 60
c 01-need-c2 window_size '{"asks":["What colour is the shape in front of you?","What colour is the shape in this picture?"],"picture":true}' 60
N2=$(python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
print(max(r("01-need-a2")["n"],r("01-need-c2")["n"]))
PY
)
if [ "$N2" != "$N" ]; then
  N=$N2; echo "override size re-derived with the projector loaded: $N"
  c 01-set2 ui_set_text "{\"id\":\"brain.nctx.value\",\"text\":\"$N\"}"
  c 01-apply2 ui_action '{"id":"brain.nctx.apply"}' 200
  loaded 01-wait2 $N
fi

mark "before step 1a"
# 1a. A fact planted early is answered while the window holds it (six exchanges fit the room).
c 01a-reset reset_chat '{}'
seed 01a-seed 6 1
c 01a-ask timeline_turn '{"text":"What is my dog called?"}' 90
ck "$EV/p2-01a-ask.json" '"biscuit" in r["reply"].lower()' "a fact planted early in the window is answered"

mark "before step 1b"
# 1b. The history in use is the room less less than one exchange; nothing is over n less the reply reserve; RAM holds exactly the window.
c 01b-reset reset_chat '{}'
seed 01b-seed 40 0
ck "$EV/p2-01b-seed.json" 'r["count"]==80' "RAM holds all 80 seeded messages: there is no entry cap"
c 01b-turn timeline_turn '{"text":"What was the very first question I asked?"}' 90
c 01b-budget budget_state '{"rows":20}'
c 01b-state state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b=r("01b-budget"); s=r("01b-state")["llm"]["prefix"]; kept=s["historyKept"]; t=r("01b-turn"); hist=kept-2*len(t.get("toolCalls",[])); one=2*(b["h"]/hist+b["T"]/kept)
ok=[]
def chk(name,cond,detail): ok.append(cond); print(("PASS " if cond else "FAIL ")+name+" "+detail)
chk("the window was cut by the room (it holds fewer than the seeded messages)",kept<80,f"kept {kept}")
chk("the history in use is at most H and within one exchange of it",0<=b["free"]<one,f"H {b['H']} h {b['h']} free {b['free']} one exchange {one:.0f}")
chk("no prompt is over n less the reply reserve",s["lastTotal"]<=b["n"]-b["R"],f"prompt {s['lastTotal']} n {b['n']} R {b['R']}")
chk("RAM holds the window and the reply, nothing in front of it",b["history"]["messages"]==kept+1,f"RAM {b['history']['messages']} window {kept}")
sys.exit(0 if all(ok) else 1)
PY

mark "before step 1c"
# 1c. A picture turn is counted: it counted: h grows by at least its measured image tokens.
c 01c-reset reset_chat '{}'
# The first turn is a text turn: with the camera off no picture is taken (the look tool is not on offer), so h before the picture holds none.
c 01c-cam0 state '{}'; CAMMODE=$(val 01c-cam0 "r['settings']['camera']['mode']")
# The picture turn is answered from the attached picture alone: with the camera on the model may call `look` and answer from the camera instead, so the
# camera stays off. The projector is loaded only while the camera mode is not off (VisionCoordinator), and this step needs it: it is loaded once here, from
# the path the app itself holds for the active model (the state's local models: `mmprojRelativePath`, under Documents/models), after the text turn, long
# after the coordinator unloaded it when the camera went off. Each is asserted before the turn; the criterion below is unchanged.
PROJ=$(python3 -I - "$EV/p2-01c-cam0.json" <<'PY'
import json,sys,os
d=json.load(open(sys.argv[1])); r=d.get("result",d)
active=os.path.basename(r["settings"]["activeModelID"])
for m in r["localModels"]["models"]:
    if os.path.basename(m["id"])==active and m.get("mmprojRelativePath"): print("models/"+m["mmprojRelativePath"]); break
PY
)
[ -n "$PROJ" ] || { echo "FAIL step 1c: the active model has no projector in the app's model list (p2-01c-cam0.json)"; exit 1; }
isok() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get('ok') is True else 1)" "$EV/p2-$1.json"; }
c 01c-camoff set_setting '{"key":"camera.mode","value":"off"}'
c 01c-t0 timeline_turn '{"text":"What colour is the shape in front of you?"}' 90
c 01c-b0 budget_state '{}'
c 01c-vis1 vision_load "{\"path\":\"$PROJ\"}" 120; isok 01c-vis1 || { echo "FAIL step 1c: the projector did not load: $(head -c 300 "$EV/p2-01c-vis1.json")"; exit 1; }
c 01c-attach attach_image '{"path":"red-circle.png"}'; isok 01c-attach || { echo "FAIL step 1c: the picture was not attached: $(head -c 300 "$EV/p2-01c-attach.json")"; exit 1; }
c 01c-vis2 vision_state '{}'
[ "$(val 01c-vis2 "r['loaded'] is True and r['pendingImages'] == 1")" = True ] || { echo "FAIL step 1c: before the picture turn the projector is not loaded or the picture is not pending: $(head -c 300 "$EV/p2-01c-vis2.json")"; exit 1; }
c 01c-t1 timeline_turn '{"text":"What colour is the shape in this picture?"}' 90
c 01c-b1 budget_state '{}'
c 01c-camback set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
a,b=r("01c-b0"),r("01c-b1"); grow=b["h"]-a["h"]
t=r("01c-t1")["reply"].lower()
image=b["history"]["imageTokens"]   # what the projector measured for the picture
ok1=grow>=image>0
print(("PASS " if ok1 else "FAIL ")+f"h grew by {grow}, at least the picture's measured {image} tokens")
ok2="red" in t
print(("PASS " if ok2 else "FAIL ")+f"the reply names the picture's colour: {t[:120]!r}")
sys.exit(0 if ok1 and ok2 else 1)
PY

mark "before step 1d"
# 1d. A relaunch restores the newest whole exchanges that fit n; the next turn's window is H again.
c 01d-reset reset_chat '{}'
seed 01d-seed 40 0
c 01d-turn timeline_turn '{"text":"Name a colour."}' 90
c 01d-before timeline_window '{}'
d terminate > /dev/null; d launch > "$EV/p2-01d-launch.log" 2>&1
c 01d-ready wait_ready '{"timeout":240}' 260
c 01d-llm llm_config '{"maxTokens":48,"greedy":true}'
c 01d-after timeline_window '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b,a=r("01d-before"),r("01d-after")
ok=a["count"]>=b["count"] and a["messages"][0]["role"]=="user" and a["messages"][-1]["id"]==b["messages"][-1]["id"]
print(("PASS " if ok else "FAIL ")+f"restore by token count: {a['count']} messages restored, the window had {b['count']}, newest message the same, starts on a user turn")
sys.exit(0 if ok else 1)
PY
c 01d-turn2 timeline_turn '{"text":"Name another colour."}' 90
c 01d-budget budget_state '{}'
c 01d-state state '{}'
ck "$EV/p2-01d-budget.json" 'r["free"]>=0 and r["h"]<=r["H"]' "after the restore the next turn's window is cut to H"
mark "end"
echo "C03 $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
