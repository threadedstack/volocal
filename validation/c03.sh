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
seed() {   # <tag> <exchanges> <plant 0|1>
  local body; body=$(python3 -I - "$2" "$3" <<'PY'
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
)
  c "$1" seed_history "$body" 120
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

# 1. A small user-override size: the window fills in seconds. The size is set on the Brain tab, which must be on screen for its controls to exist.
c 01-open open_settings '{"tab":"brain"}'
c 01-set ui_set_text '{"id":"brain.nctx.value","text":"1024"}'
c 01-apply ui_action '{"id":"brain.nctx.apply"}' 200
loaded 01-wait 1024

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
c 01c-t0 timeline_turn '{"text":"What colour is the shape in front of you?"}' 90
c 01c-b0 budget_state '{}'
c 01c-attach attach_image '{"path":"red-circle.png"}'
c 01c-t1 timeline_turn '{"text":"What colour is the shape in this picture?"}' 90
c 01c-b1 budget_state '{}'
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

mark "before step 2"
# 2. The automatic size: fill the window, read it once, report; then a normal turn against the baseline. (The relaunch closed the Brain tab.)
c 02-open open_settings '{"tab":"brain"}'
c 02-reset ui_action '{"id":"brain.nctx.reset"}' 200
loaded 02-wait auto
# The fill is derived from `free`, not typed: two probe turns (20 and 40 seeded exchanges) give the tokens one exchange takes in the history
# and the tokens the template adds per exchange; the window is then filled to leave room for exactly the turns the script runs after the read.
TURNS=6   # the timed turns that follow the read: three first-token turns and three first-audio turns
probe() {   # <tag> <exchanges>: seed, take one turn, report H, T, h and the messages the window kept
  c "02-$1-reset" reset_chat '{}'
  seed "02-$1-seed" "$2" 0
  c "02-$1-turn" timeline_turn '{"text":"Say one short sentence about the number 5."}' 90
  c "02-$1-b" budget_state '{}'
  c "02-$1-s" state '{}'
}
probe p20 20; mark "probe 20"
probe p40 40; mark "probe 40"
read NEED EXCH < <(python3 -I - "$EV" "$TURNS" <<'PY'
import json,sys,math
ev,turns=sys.argv[1],int(sys.argv[2])
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b20,b40,s20,s40=r("02-p20-b"),r("02-p40-b"),r("02-p20-s")["llm"]["prefix"],r("02-p40-s")["llm"]["prefix"]
k20,k40=s20["historyKept"]/2,s40["historyKept"]/2          # exchanges in each window (the newest question counts half)
e_msg=b40["h"]/k40                                          # tokens of one exchange in the history
t_ex=max(0,(b40["T"]-b20["T"])/(k40-k20)) if k40>k20 else 0 # tokens the template adds per exchange
exch=e_msg+t_ex
# free after N exchanges is about H40 + t_ex*(k40) - exch*N: leave room for the turns that follow.
n=int((b40["H"]+t_ex*k40-turns*exch)/exch)
print(max(1,n),math.ceil(exch))
PY
)
echo "fill: $NEED exchanges of about $EXCH tokens each"
c 02-reset-chat2 reset_chat '{}'
seed 02-fill "$NEED" 0
c 02-read timeline_turn '{"text":"What was the very first question I asked?","timeout":300}' 320
c 02-rb budget_state '{}'
c 02-rs state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b,t,s=r("02-rb"),r("02-read"),r("02-rs")["llm"]["prefix"]
print("full-window read: %d tokens read in the first token of %.0f ms (n %d, H %d, h %d)"%(s["lastTotal"],t["firstTokenMs"],b["n"],b["H"],b["h"]))
ok=s["lastTotal"]<=b["n"]-b["R"] and 0<=b["free"]
print(("PASS " if ok else "FAIL ")+"the full window's prompt is inside n less the reply reserve")
sys.exit(0 if ok else 1)
PY
c 02-mem memory '{}'
ck "$EV/p2-02-rb.json" "r['free']>=$TURNS*$EXCH" "after the read the window has room for the $TURNS timed turns (free >= $TURNS exchanges of about $EXCH tokens)"; mark "full-window read"
c 02-n0 timeline_turn '{"text":"Say one short sentence about the number 0."}' 150
c 02-n1 timeline_turn '{"text":"Say one short sentence about the number 1."}' 150
c 02-n2 timeline_turn '{"text":"Say one short sentence about the number 2."}' 150
for i in 0 1 2; do c "02-a$i" tts_capture "{\"llm\":\"Say one short sentence about the number $i.\",\"serial\":true}" 200; done
python3 -I - "$EV" "$BASE" <<'PY' || fail=1
import json,sys
ev,base=sys.argv[1:3]; b=json.load(open(base))
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
ft=sorted(r(f"02-n{i}")["firstTokenMs"] for i in range(3))[1]
fa=sorted(r(f"02-a{i}")["firstAudioMs"] for i in range(3))[1]
okt=ft<=b["median"]+b["spread"]; oka=fa<=b["audioMedian"]+b["audioSpread"]
print(("PASS " if okt else "FAIL ")+f"a normal turn's first token {ft:.0f} ms against the baseline {b['median']:.0f} ms (its own spread {b['spread']:.0f} ms)")
print(("PASS " if oka else "FAIL ")+f"a normal turn's first audio {fa:.0f} ms against the baseline {b['audioMedian']:.0f} ms (its own spread {b['audioSpread']:.0f} ms)")
sys.exit(0 if okt and oka else 1)
PY
mark "end"
echo "C03 $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
