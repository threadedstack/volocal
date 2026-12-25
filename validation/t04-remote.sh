#!/usr/bin/env bash
# covers: Volocal/Tools/MemoryTool.swift Volocal/Tools/ToolLoop.swift Volocal/Tools/ToolTypes.swift Volocal/Tools/Formats/OpenAIToolFormat.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift scripts/mac-llm-server.sh
# serial-audio
# T04 on-device validation (the memory tool, remote model): a fact planted days ago and left outside the live window is asked
# about with automatic recall off and no note or summary in the timeline; the Mac server (llama-server, tools adapter) calls
# `search_memory` and answers from the result; the step is `tool` rows between the question and the reply, it is in the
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
relaunch() { $D terminate > /dev/null; $D launch > "$EV/remote-$1-launch.log" 2>&1; c "$1-ready" wait_ready '{"timeout":240}' 260; c "$1-isolate" mic_isolate '{"on":true}'; }

# What this script changes is put back on exit.
MODE=$($D cmd get_settings '{}' 2>/dev/null | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["result"]["llm"]["mode"])' 2>/dev/null || echo localOnly)
restore() {
  c 99-recall set_setting '{"key":"memory.autoRecall","value":true}'
  c 99-wait set_setting '{"key":"memory.longestWait","value":"auto"}'
  c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c 99-remote set_remote "{\"baseURL\":\"$BASE\"}"
  c 99-erase timeline_erase '{}'
}
trap restore EXIT

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/remote-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-llm llm_config '{"maxTokens":160}'
c 00-erase timeline_erase '{}'
c 00-recall set_setting '{"key":"memory.autoRecall","value":false}'
c 00-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
c 00-mode set_llm_mode '{"mode":"remoteOnly"}'

# 1. The fact is outside the live window and no note or summary exists.
c 01-seed timeline_seed '{"turns":[
 {"role":"user","text":"The name of my pet axolotl is Gwendolyn Fizzwick.","daysAgo":5},
 {"role":"assistant","text":"Gwendolyn Fizzwick, what a wonderful name for an axolotl.","daysAgo":5}]}'
ck "$EV/remote-01-seed.json" 'r["ok"] and r["rows"]==2' "the past turns are saved and outside the live window"
c 01-tl timeline_state '{}'
ck "$EV/remote-01-tl.json" 'r["notes"]==0 and r["summaries"]==0' "no note or summary exists: the fact can only come from the saved turns"

# 2. Time bound: the user's wait is set small; the tool's result is within the bound (the setting exists once T03/C01 are in this tree).
c 02-seed timeline_seed "$(python3 -I - <<'PY'
import json
t=[]
for i in range(12):
    t.append({"role":"user","text":"Wonderful squirrel number %d visited the garden feeder this morning and ate a whole lot of seeds."%i,"daysAgo":2})
    t.append({"role":"assistant","text":"Squirrel number %d sounds like a happy visitor, I hope the feeder had plenty of seeds left."%i,"daysAgo":2})
print(json.dumps({"turns":t,"reset":True}))
PY
)"
c 02-wait set_setting '{"key":"memory.longestWait","value":0.05}'
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("ok") else 1)' "$EV/remote-02-wait.json" 2>/dev/null; then
  c 02-small memory_tool_run '{"query":"squirrel feeder seeds"}'
  ck "$EV/remote-02-small.json" 'r["bound"] is not None and r["tokens"]<=r["bound"]' "with the wait set small the call's result is within it"
  c 02-big set_setting '{"key":"memory.longestWait","value":600}'
else
  echo "NOTE the user's wait setting is not in this tree yet (T03/C01 integrate first): the time-bound step runs after them"
fi

# 3. End to end through the OpenAI tools adapter: the server's model calls the tool and answers from the result.
c 03-reset reset_chat '{}'
c 03-turn timeline_turn '{"text":"What did I tell you earlier about the name of my pet axolotl? It is not in this conversation, so look it up."}' 150
c 03-tools tool_state '{}'
c 03-state state '{}'
c 03-rows timeline_rows '{"last":8}'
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
ck2 "$EV/remote-03-window.json" "$EV/remote-04-window.json" '[(m["id"],m["role"],m["text"]) for m in a["messages"] if m["role"]!="assistant" or m["text"]]==[(m["id"],m["role"],m["text"]) for m in b["messages"] if m["role"]!="assistant" or m["text"]] and "tool" in [m["role"] for m in b["messages"]]' "the restored window holds the tool step with the same entries as before the relaunch"

restore; trap - EXIT
[ $fail = 0 ] && echo "T04 on-device validation (remote): all steps passed" || { echo "T04 on-device validation (remote): FAILED"; exit 1; }
