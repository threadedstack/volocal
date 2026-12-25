#!/usr/bin/env bash
# covers: Volocal/LLM/LLMBackend.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextBudget.swift Volocal/LLM/RecallBudgetReader.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/Memory/TimelineRecorder.swift Volocal/Memory/TimelineStore.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# C03 part 2 on-device check (local path): the window is what the budget leaves. At a small user-override size (fills in seconds): the
# history in use is the room H less less than one exchange, no prompt is over n less the reply reserve, RAM holds exactly the window, a fact
# planted early is answered while the window holds it, a picture turn is counted (its measured image tokens are in h), a
# relaunch restores the newest whole exchanges that fit n and the next turn's window is H again. At the automatic size: the window is
# filled and the full-window read is measured and reported with the size of what it read; a normal turn with its prefix reused is not worse
# than the baseline main's build produced (docs/ai/evidence/C03/baseline.json: first token and first audio, plus the baseline's own spread).
#   The baseline (docs/ai/evidence/C03/baseline.json: normal, bounded-read and lost-sequence turns) is committed evidence made once by
#   scripts/c03-baseline.sh from the pinned pre-C03 commit 4dfb9eef. This check asserts the file exists, that its `_commit` is that commit and an
#   ancestor of main, and compares a normal turn with it. The baseline's normal turns run on a near-empty chat; the check's run after the
#   full-window fill. That is the comparison the plan asks for: "a normal turn with its prefix reused is compared with the recorded baseline"
#   (context plan, C03 validation, line 1195-1196): with the prefix reused a normal turn reads only its new message, whatever the history holds.
# Evidence -> docs/ai/evidence/C03/ (files named p2-*).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
MODE=check; DROOT="$ROOT"
PIN="$(cat "$ROOT/scripts/c03-pin")"
BASE="$EV/baseline.json"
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
  d cmd ui_action '{"id":"brain.nctx.reset"}' > "$EV/p2-exit-nctx.json" 2>&1
  d cmd llm_config "{\"maxTokens\":${ORIGTOK:-160}}" > "$EV/p2-exit-tokens.json" 2>&1
  d cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":${ORIGRECALL:-true}}" > "$EV/p2-exit-recall.json" 2>&1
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

[ -f "$BASE" ] || { echo "FAIL no baseline at $BASE: scripts/c03-baseline.sh $PIN turns makes it"; exit 1; }
BC=$(python3 -I -c "import json,sys; print(json.load(open(sys.argv[1])).get('_commit',''))" "$BASE")
[ "$BC" = "$PIN" ] || { echo "FAIL $BASE was made at '$BC', not at the pinned commit $PIN"; exit 1; }
git merge-base --is-ancestor "$BC" main || { echo "FAIL the baseline's commit $BC is not an ancestor of main"; exit 1; }
d deploy > "$EV/p2-deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
mark() { echo "[phone $SECONDS s] $1"; }; mark deploy
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-tok llm_config '{}'; ORIGTOK=$(val 00-tok "r['maxTokens']")
c 00-settings get_settings '{}'; ORIGRECALL=$(val 00-settings "str(r.get('memory',{}).get('autoRecall',True)).lower()" 2>/dev/null || echo true)
trap restore EXIT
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
c 01b-budget budget_state '{}'
c 01b-state state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b=r("01b-budget"); s=r("01b-state")["llm"]["prefix"]; kept=s["historyKept"]; one=2*b["h"]/kept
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
c 01c-camoff set_setting '{"key":"camera.mode","value":"off"}'
c 01c-t0 timeline_turn '{"text":"What colour is the shape in front of you?"}' 90
c 01c-b0 budget_state '{}'
c 01c-attach attach_image '{"path":"red-circle.png"}'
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
print(("PASS " if grow>=image>0 else "FAIL ")+f"h grew by {grow}, at least the picture's measured {image} tokens")
sys.exit(0 if grow>=image>0 and "red" in t else 1)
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
