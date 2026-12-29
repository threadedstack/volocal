#!/usr/bin/env bash
# covers: docs/ai/evidence/T04/call-calibration.json VolocalTests/Resources/calculate-call-calibration.json Volocal/Tools/NativeToolCalling.swift Volocal/Tools/Formats Volocal/Tools/MemoryTool.swift Volocal/Tools/ToolLoop.swift Volocal/Tools/ToolTypes.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# T04 on-device validation (the memory tool, local model): turns planted days ago and left outside the live window
# (`timeline_seed` ends with Reset chat) are found by `memory_tool_run` (dated lines, no cut; date arguments; a bad
# argument is an error; nothing found; the result within the bound of the user's wait). End to end, with automatic recall off
# and no note or summary in the timeline: the model on the phone, with the wait set small, writes the call in its own native format and answers from
# the result; the step is `tool` rows between the question and the reply, and it is in the restored window after a relaunch.
# Evidence -> docs/ai/evidence/T04/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T04"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/local-*.json
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
ck2() { python3 -I - "$1" "$2" "$3" "$4" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a) if isinstance(a,dict) else a; b=json.load(open(sys.argv[2])); b=b.get("result",b)
ok=bool(eval(sys.argv[3]))
print(("PASS " if ok else "FAIL ")+sys.argv[4]); sys.exit(0 if ok else 1)
PY
}
c() { local n="local-$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# sset <name> <json>: set_setting, and the command must have succeeded: a setting that does not exist fails the check.
sset() { local n="$1"; c "$n" set_setting "$2"; python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") else 1)' "$EV/local-$n.json" && echo "PASS set_setting $2" || { echo "FAIL set_setting $2 ($(head -c 200 "$EV/local-$n.json"))"; fail=1; }; }
relaunch() { $D terminate > /dev/null; $D launch > "$EV/local-$1-launch.log" 2>&1; c "$1-ready" wait_ready '{"timeout":240}' 260; c "$1-isolate" mic_isolate '{"on":true}'; }

# What this script changes is put back on exit.
CAMMODE=""; CAMCHANGED=0; RECALL0=""
restore() {
  c 99-hold idle_hold '{"jobs":[]}'
  [ "$CAMCHANGED" = 1 ] && [ -n "$CAMMODE" ] && c 99-camera set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"
  [ -n "$RECALL0" ] && sset 99-recall "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  sset 99-wait '{"key":"memory.longestWaitSeconds","value":"auto"}'
  c 99-mode set_llm_mode '{"mode":"localOnly"}'
  c 99-erase timeline_erase '{}'
}
trap restore EXIT

$D deploy > "$EV/local-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-llm llm_config '{"maxTokens":160}'
c 00-hold idle_hold '{"jobs":["notes"]}'   # no note exists for the run: the planted turns are the only memory
c 00-erase timeline_erase '{}'
# The camera is off for the run: `look` is not on offer, so the question's wording cannot send the model to the camera; the setting is read first and put back.
c 00-cam0 state '{}'
CAMMODE=$(python3 -I -c "import json; d=json.load(open('$EV/local-00-cam0.json')); print(d.get('result',d)['settings']['camera']['mode'])" 2>/dev/null)
[ -n "$CAMMODE" ] || { echo "FAIL could not read camera.mode before changing it"; exit 1; }
CAMCHANGED=1
c 00-camoff set_setting '{"key":"camera.mode","value":"off"}'
# The facts must reach the model through the tool alone: automatic recall off (the setting exists once T03 is in this tree).
RECALL0=$(python3 -I -c "import json; d=json.load(open('$EV/local-00-cam0.json')); print(json.dumps(d.get('result',d)['settings']['memory']['autoRecall']))" 2>/dev/null)
[ -n "$RECALL0" ] || { echo "FAIL could not read memory.autoRecall before changing it"; exit 1; }
sset 00-recall '{"key":"memory.autoRecall","value":false}'

# 1. The tool is registered and offered; the planted turns are outside the live window; no note or summary exists.
c 01-state tool_state '{}'
ck "$EV/local-01-state.json" '"search_memory" in r["enabled"] and "search_memory" in r["registered"]' "search_memory is registered and enabled"
c 01-seed timeline_seed '{"turns":[
 {"role":"user","text":"The name of my pet axolotl is Gwendolyn Fizzwick.","daysAgo":5},
 {"role":"assistant","text":"Gwendolyn Fizzwick, what a wonderful name for an axolotl.","daysAgo":5},
 {"role":"user","text":"The garage door code is 4471.","daysAgo":3},
 {"role":"assistant","text":"Noted, the garage door code is safe with me.","daysAgo":3}]}'
ck "$EV/local-01-seed.json" 'r["ok"] and r["rows"]==4' "four past turns saved, then Reset chat: they are outside the live window"
c 01-window timeline_window '{}'
ck "$EV/local-01-window.json" 'r["count"]==0' "the live window is empty"
c 01-tl timeline_state '{}'
ck "$EV/local-01-tl.json" 'r["notes"]==0 and r["summaries"]==0' "no note or summary exists: the fact can only come from the saved turns"

# 2. memory_tool_run returns the planted turn as dated lines.
c 02-run memory_tool_run '{"query":"what is the name of my pet axolotl"}'
ck "$EV/local-02-run.json" 'r["kind"]=="ok" and "Fizzwick" in r["text"] and r["text"].startswith("[20") and ", user]" in r["text"] and r["tokens"]>0' "the planted turn is returned as a dated line [date, speaker] text"
FROM=$(date -v-6d +%Y-%m-%d); TO=$(date -v-4d +%Y-%m-%d); LATE=$(date -v-2d +%Y-%m-%d)
c 02-dates memory_tool_run "{\"query\":\"axolotl garage\",\"from\":\"$FROM\",\"to\":\"$TO\",\"limit\":5}"
ck "$EV/local-02-dates.json" '"Fizzwick" in r["text"] and "garage" not in r["text"].lower()' "from / to keep only the turns of those days"
c 02-later memory_tool_run "{\"query\":\"axolotl\",\"from\":\"$LATE\"}"
ck "$EV/local-02-later.json" 'r["kind"]=="ok" and r["text"]=="nothing found"' "a date range without the turn: nothing found"
c 02-none memory_tool_run '{"query":"submarine periscope"}'
ck "$EV/local-02-none.json" 'r["kind"]=="ok" and r["text"]=="nothing found"' "an unknown subject: nothing found"
c 02-unreadable memory_tool_run '{"query":"axolotl","from":"last tuesday"}'
ck "$EV/local-02-unreadable.json" 'r["kind"]=="ok" and "Fizzwick" in r["text"]' "a day that is not readable is absent: the search runs without a lower bound"
c 02-bad memory_tool_run '{"query":"axolotl","from":5}'
ck "$EV/local-02-bad.json" 'r["kind"]=="error" and len(r["text"])>0' "a date that is not a string is an error result the model can read"
c 02-noquery memory_tool_run '{"limit":2}'
ck "$EV/local-02-noquery.json" 'r["kind"]=="error"' "a missing query is an error result"
c 02-limit memory_tool_run '{"query":"axolotl garage","limit":1}'
ck "$EV/local-02-limit.json" 'r["kind"]=="ok" and len([l for l in r["text"].split("\n") if l.startswith("[")])<=2' "the model's limit of 1 returns one hit (the turn and its neighbour)"

# 3. The time bound: with the user's wait set small the result is within it; a long wait admits the whole of it.
c 03-seed timeline_seed "$(python3 -I - <<'PY'
import json
t=[]
for i in range(12):
    t.append({"role":"user","text":"Wonderful squirrel number %d visited the garden feeder this morning and ate a whole lot of seeds."%i,"daysAgo":2})
    t.append({"role":"assistant","text":"Squirrel number %d sounds like a happy visitor, I hope the feeder had plenty of seeds left."%i,"daysAgo":2})
print(json.dumps({"turns":t,"reset":True}))
PY
)"
# The squirrel rows are near-duplicates, so the gate (a clear gap) would pass none: the model's own limit asks for them, and both ceilings still apply.
# A first turn makes the read speed known. The wait is then derived from it: twice what the larger of one squirrel hit and one axolotl hit
# takes to read, so the bound fits at least one hit and is far below the whole squirrel result.
c 03-warm timeline_turn '{"text":"Say hello in one short sentence."}' 90
c 03-reset reset_chat '{}'
sset 03-wait-large '{"key":"memory.longestWaitSeconds","value":600}'
c 03-one-s memory_tool_run '{"query":"squirrel feeder seeds","limit":1}'
c 03-one-a memory_tool_run '{"query":"name of my pet axolotl","limit":1}'
c 03-speed memory_tool_bounds '{}'
WAIT=$(python3 -I - "$EV/local-03-one-s.json" "$EV/local-03-one-a.json" "$EV/local-03-speed.json" <<'PY'
import json,sys
def r(p):
    d=json.load(open(p)); return d.get("result",d)
t=max(r(sys.argv[1])["tokens"],r(sys.argv[2])["tokens"]); v=r(sys.argv[3])["readSpeed"]
print(round(max(0.001,2*t/v),3))   # the 2 x is a margin of this script only; the bound it gives is asserted against the measured hit sizes below
PY
)
echo "wait derived from the measured read speed: ${WAIT}s"
sset 03-wait-small "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT}"
c 03-bounds memory_tool_bounds '{}'
ck2 "$EV/local-03-bounds.json" "$EV/local-03-one-s.json" 'a["bound"] is not None and a["bound"]>=b["tokens"]' "the bound in force fits at least one hit"
c 03-small memory_tool_run '{"query":"squirrel feeder seeds","limit":24}'
sset 03-wait-large '{"key":"memory.longestWaitSeconds","value":600}'
c 03-big memory_tool_run '{"query":"squirrel feeder seeds","limit":24}'
ck "$EV/local-03-small.json" 'r["bound"] is not None and r["text"]!="nothing found" and 0<r["tokens"]<=r["bound"]' "with the wait set small the call's result is within the bound"
ck2 "$EV/local-03-small.json" "$EV/local-03-big.json" 'b["bound"] is not None and a["text"]!="nothing found" and b["tokens"]<=b["bound"] and a["tokens"]<b["tokens"] and a["bound"]<b["bound"]' "a longer wait admits more, still within its bound"
sset 03-wait-e2e "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT}"
c 03-bounds-e2e memory_tool_bounds '{}'
ck "$EV/local-03-bounds-e2e.json" 'r["bound"] is not None' "the bound is in force for the model turn that follows"

# 4. End to end on the phone: the model asks for the fact with the tool, in its own native format, and answers from the result.
c 04-reset reset_chat '{}'
c 04-offered tool_state '{}'
ck "$EV/local-04-offered.json" 'r["enabled"]==["search_memory","knowledge_search","calculate"]' "the tools on offer for the model turn are exactly search_memory, knowledge_search and calculate"
c 04-turn timeline_turn '{"text":"What did I tell you earlier about the name of my pet axolotl? It is not in this conversation, so look it up."}' 150
c 04-tools tool_state '{}'
c 04-rows timeline_rows '{"last":8}'
ck "$EV/local-04-tools.json" 'all(c=="search_memory" for s in r["lastSteps"] for c in s["calls"])' "every call the model made is search_memory"
ck "$EV/local-04-tools.json" 'any("search_memory" in s["calls"] for s in r["lastSteps"])' "the model called search_memory"
ck "$EV/local-04-tools.json" 'r["format"] is not None and any(s["calls"] for s in r["lastSteps"])' "the local model wrote the call in its own native format"
ck "$EV/local-04-tools.json" 'any(x["name"]=="search_memory" and x["kind"]=="ok" and "Fizzwick" in (x["text"] or "") for s in r["lastSteps"] for x in s["results"])' "the tool result holds the planted turn"
ck "$EV/local-04-turn.json" '"fizzwick" in r["reply"].lower() or "gwendolyn" in r["reply"].lower()' "the reply answers from the result"
python3 -I - "$EV/local-04-rows.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); rows=d.get("result",d)["rows"]
u=max(i for i,x in enumerate(rows) if x["role"]=="user"); seg=rows[u:]
ok=len(seg)>=3 and seg[-1]["role"]=="assistant" and all(x["role"]=="tool" for x in seg[1:-1]) and any(x.get("tool")=="search_memory" for x in seg[1:-1])
print(("PASS " if ok else "FAIL ")+"the result is a tool row between the question and the reply"); sys.exit(0 if ok else 1)
PY
c 04-window timeline_window '{}'

# 5. After a relaunch the tool step is in the restored window with its exchange, in order.
relaunch 05
c 05-window timeline_window '{}'
python3 -I - "$EV/local-04-window.json" "$EV/local-05-window.json" <<'PY' || fail=1
import json,sys
def load(p):
    d=json.load(open(p)); return d.get("result",d)["messages"]
a,b=load(sys.argv[1]),load(sys.argv[2])
def key(m):   # the step's assistant entry gets a new id at restore: it is compared by its text and calls
    return (m["role"],m["text"],tuple(m["calls"])) if m["calls"] else (m["role"],m["id"],m["text"],m["resultFor"])
same=[key(m) for m in a if m["role"]!="assistant" or m["text"] or m["calls"]]==[key(m) for m in b if m["role"]!="assistant" or m["text"] or m["calls"]]
# every result follows its step's assistant entry in the order the calls were made
order=True; i=0
while i<len(b):
    if b[i]["calls"]:
        j=i+1; res=[]
        while j<len(b) and b[j]["role"]=="tool": res.append(b[j]["resultFor"]); j+=1
        order = order and res==b[i]["calls"]
        i=j
    else: i+=1
ok=same and order and any(m["role"]=="tool" for m in b)
print(("PASS " if ok else "FAIL ")+"the restored window holds the tool step: same ids for the user, result and reply entries, the step by its text and calls, results in call order"); sys.exit(0 if ok else 1)
PY

# 6. A false call costs a turn but not its answer: the unrelated phrase of the offer this turn has (search_memory + knowledge_search + calculate) of the committed
# calibration table of `calculate` (`three-tools` set) with the highest p (whether or not it reaches that offer's threshold), asked as a real turn against a memory that holds nothing relevant. The reply must be there and say nothing of an empty or
# failed search; the first-word delay and whether the tool was called are recorded (recorded, not bounded).
PHRASE=$(python3 -I - <<'PY'
import json
d=json.load(open("VolocalTests/Resources/calculate-call-calibration.json"))
import sys; sys.stderr.write("threshold of the offer search_memory + knowledge_search + calculate %s\n" % d["threshold"]["value"])
rows=[r for r in d["table"]["three-tools"] if r["expect"]=="none"]
print(max(rows,key=lambda r:r["p"])["text"])
PY
)
[ -n "$PHRASE" ] || { echo "FAIL no unrelated phrase in the calibration table"; fail=1; }
c 06-reset reset_chat '{}'
c 06-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$PHRASE")" 150
c 06-tools tool_state '{}'
ck "$EV/local-06-turn.json" 'len(r["reply"].strip())>0' "a false call still answers: the reply to \"$PHRASE\" is not empty"
ck "$EV/local-06-turn.json" 'not any(w in r["reply"].lower() for w in ("nothing found","not found","couldn\x27t find","could not find","failed","unable to search","no results","no matches"))' "the reply says nothing of an empty or failed search"
CALLED=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print(any(s["calls"] for s in r["lastSteps"]))' "$EV/local-06-tools.json")
FIRSTWORD=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print(round(r["firstTokenMs"]))' "$EV/local-06-turn.json")
echo "RECORDED the false-call turn: tool called=$CALLED, first-word delay ${FIRSTWORD} ms (recorded, not bounded)"

restore; trap - EXIT
[ $fail = 0 ] && echo "T04 on-device validation (local): all steps passed" || { echo "T04 on-device validation (local): FAILED"; exit 1; }
