#!/usr/bin/env bash
# covers: Volocal/Tools/NativeToolCalling.swift Volocal/Tools/Formats Volocal/Tools/MemoryTool.swift Volocal/Tools/ToolLoop.swift Volocal/Tools/ToolTypes.swift Volocal/Tools/Formats/OpenAIToolFormat.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift scripts/mac-llm-server.sh
# serial-audio
# T04 on-device validation (the memory tool, remote model): a fact planted days ago and left outside the live window is asked
# about with automatic recall off and no note or summary in the timeline; the Mac server (llama-server, tools adapter) calls
# `search_memory` and answers from the result with the wait still small; the step is `tool` rows between the question and the reply, it is in the
# restored window after a relaunch, and with the user's wait set small the tool's result is within it.
# Evidence -> docs/ai/evidence/T04/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T04"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/remote-*.json
D=scripts/device.sh
BASE="http://100.119.72.125:8080/v1"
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
c() { local n="remote-$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# sset <name> <json>: set_setting, and the command must have succeeded: a setting that does not exist fails the check.
sset() { local n="$1"; c "$n" set_setting "$2"; python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") else 1)' "$EV/remote-$n.json" && echo "PASS set_setting $2" || { echo "FAIL set_setting $2 ($(head -c 200 "$EV/remote-$n.json"))"; fail=1; }; }
relaunch() { $D terminate > /dev/null; $D launch > "$EV/remote-$1-launch.log" 2>&1; c "$1-ready" wait_ready '{"timeout":240}' 260; c "$1-isolate" mic_isolate '{"on":true}'; }

# What this script changes is put back on exit.
MODE=$($D cmd get_settings '{}' 2>/dev/null | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["result"]["llm"]["mode"])' 2>/dev/null)
[ -n "$MODE" ] || { echo "FAIL could not read the LLM mode before changing it"; exit 1; }
CAMMODE=""; CAMCHANGED=0; RECALL0=""
restore() {
  c 99-hold idle_hold '{"jobs":[]}'
  [ "$CAMCHANGED" = 1 ] && [ -n "$CAMMODE" ] && c 99-camera set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"
  [ -n "$RECALL0" ] && sset 99-recall "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  sset 99-wait '{"key":"memory.longestWaitSeconds","value":"auto"}'
  c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c 99-remote set_remote "{\"baseURL\":\"$BASE\"}"
  c 99-llm llm_config '{"greedy":false}'
  c 99-erase timeline_erase '{}'
}
trap restore EXIT

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/remote-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
# The reply is read for a saved fact, so sampling is taken out of it (the same prompt gives the same reply), as t03-remote does; put back on exit.
c 00-llm-before llm_config '{}'
BEFORE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print([r["maxTokens"], r["temperature"], r["userSet"]])' "$EV/remote-00-llm-before.json")
[ -n "$BEFORE" ] || { echo "FAIL could not read the sampling settings before changing them"; exit 1; }
c 00-llm llm_config '{"maxTokens":160,"greedy":true}'
c 00-hold idle_hold '{"jobs":["notes"]}'   # no note exists for the run: the planted turns are the only memory
c 00-erase timeline_erase '{}'
# The camera is off for the run: `look` is not on offer, so the question's wording cannot send the model to the camera; the setting is read first and put back.
c 00-cam0 state '{}'
CAMMODE=$(python3 -I -c "import json; d=json.load(open('$EV/remote-00-cam0.json')); print(d.get('result',d)['settings']['camera']['mode'])" 2>/dev/null)
[ -n "$CAMMODE" ] || { echo "FAIL could not read camera.mode before changing it"; exit 1; }
CAMCHANGED=1
c 00-camoff set_setting '{"key":"camera.mode","value":"off"}'
RECALL0=$(python3 -I -c "import json; d=json.load(open('$EV/remote-00-cam0.json')); print(json.dumps(d.get('result',d)['settings']['memory']['autoRecall']))" 2>/dev/null)
[ -n "$RECALL0" ] || { echo "FAIL could not read memory.autoRecall before changing it"; exit 1; }
sset 00-recall '{"key":"memory.autoRecall","value":false}'
c 00-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
c 00-mode set_llm_mode '{"mode":"remoteOnly"}'

# 1. The fact is outside the live window and no note or summary exists.
c 01-seed timeline_seed '{"turns":[
 {"role":"user","text":"The name of my pet axolotl is Gwendolyn Fizzwick.","daysAgo":5},
 {"role":"assistant","text":"Gwendolyn Fizzwick, what a wonderful name for an axolotl.","daysAgo":5}]}'
ck "$EV/remote-01-seed.json" 'r["ok"] and r["rows"]==2' "the past turns are saved and outside the live window"
c 01-tl timeline_state '{}'
ck "$EV/remote-01-tl.json" 'r["notes"]==0 and r["summaries"]==0' "no note or summary exists: the fact can only come from the saved turns"

# 2. Time bound: the user's wait is set small; the tool's result is within the bound.
c 02-seed timeline_seed "$(python3 -I - <<'PY'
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
c 02-warm timeline_turn '{"text":"Say hello in one short sentence."}' 90
c 02-reset reset_chat '{}'
sset 02-wait-large '{"key":"memory.longestWaitSeconds","value":600}'
c 02-one-s memory_tool_run '{"query":"squirrel feeder seeds","limit":1}'
c 02-one-a memory_tool_run '{"query":"name of my pet axolotl","limit":1}'
c 02-speed memory_tool_bounds '{}'
WAIT=$(python3 -I - "$EV/remote-02-one-s.json" "$EV/remote-02-one-a.json" "$EV/remote-02-speed.json" <<'PY'
import json,sys
def r(p):
    d=json.load(open(p)); return d.get("result",d)
t=max(r(sys.argv[1])["tokens"],r(sys.argv[2])["tokens"]); v=r(sys.argv[3])["readSpeed"]
print(round(max(0.001,2*t/v),3))   # the 2 x is a margin of this script only; the bound it gives is asserted against the measured hit sizes below
PY
)
echo "wait derived from the measured read speed: ${WAIT}s"
sset 02-wait-small "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT}"
c 02-bounds memory_tool_bounds '{}'
ck2 "$EV/remote-02-bounds.json" "$EV/remote-02-one-s.json" 'a["bound"] is not None and a["bound"]>=b["tokens"]' "the bound in force fits at least one hit"
c 02-small memory_tool_run '{"query":"squirrel feeder seeds","limit":24}'
ck "$EV/remote-02-small.json" 'r["bound"] is not None and r["text"]!="nothing found" and 0<r["tokens"]<=r["bound"]' "with the wait set small the call's result is within the bound (a bound exists on the remote path)"
c 02-bounds-e2e memory_tool_bounds '{}'
ck "$EV/remote-02-bounds-e2e.json" 'r["bound"] is not None' "the bound is in force for the model turn that follows"

# 3. End to end through the OpenAI tools adapter: the server's model calls the tool and answers from the result.
c 03-reset reset_chat '{}'
c 03-offered tool_state '{}'
ck "$EV/remote-03-offered.json" 'r["enabled"]==["search_memory","knowledge_search","calculate"]' "the tools on offer for the model turn are exactly search_memory, knowledge_search and calculate"
c 03-turn timeline_turn '{"text":"What did I tell you earlier about the name of my pet axolotl? It is not in this conversation, so look it up."}' 150
c 03-tools tool_state '{}'
c 03-body last_remote_body '{}'   # the follow-up request after the tool result, as sent: evidence for a failure
c 03-state state '{}'
c 03-rows timeline_rows '{"last":8}'
ck "$EV/remote-03-tools.json" 'all(c=="search_memory" for s in r["lastSteps"] for c in s["calls"])' "every call the model made is search_memory"
ck "$EV/remote-03-tools.json" 'any("search_memory" in s["calls"] for s in r["lastSteps"])' "the remote model called search_memory"
ck "$EV/remote-03-tools.json" 'any(x["name"]=="search_memory" and x["kind"]=="ok" and "Fizzwick" in (x["text"] or "") for s in r["lastSteps"] for x in s["results"])' "the tool result holds the planted turn"
ck "$EV/remote-03-turn.json" '"fizzwick" in r["reply"].lower() or "gwendolyn" in r["reply"].lower()' "the reply answers from the result"
ck "$EV/remote-03-state.json" 'r["llm"]["backend"]=="remote"' "the turn ran on the remote path"
python3 -I - "$EV/remote-03-rows.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); rows=d.get("result",d)["rows"]
u=max(i for i,x in enumerate(rows) if x["role"]=="user"); seg=rows[u:]
ok=len(seg)>=3 and seg[-1]["role"]=="assistant" and all(x["role"]=="tool" for x in seg[1:-1]) and any(x.get("tool")=="search_memory" for x in seg[1:-1])
print(("PASS " if ok else "FAIL ")+"the result is a tool row between the question and the reply"); sys.exit(0 if ok else 1)
PY
c 03-window timeline_window '{}'

# 4. After a relaunch the tool step is in the restored window with its exchange.
relaunch 04
c 04-window timeline_window '{}'
python3 -I - "$EV/remote-03-window.json" "$EV/remote-04-window.json" <<'PY' || fail=1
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

restore; trap - EXIT
ck "$EV/remote-99-llm.json" "[r['maxTokens'], r['temperature'], r['userSet']] == $BEFORE" "the reply cap and sampling are back as they were before the check"
[ $fail = 0 ] && echo "T04 on-device validation (remote): all steps passed" || { echo "T04 on-device validation (remote): FAILED"; exit 1; }
