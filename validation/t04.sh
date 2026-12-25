#!/usr/bin/env bash
# covers: Volocal/Tools/MemoryTool.swift Volocal/Tools/ToolLoop.swift Volocal/Tools/ToolTypes.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# T04 on-device validation (the memory tool, local model): turns planted days ago and left outside the live window
# (`timeline_seed` ends with Reset chat) are found by `memory_tool_run` (dated lines, no cut; date arguments; a bad
# argument is an error; nothing found; the result within the bound of the user's wait). End to end, with automatic recall off
# and no note or summary in the timeline: the model on the phone writes the call in its own native format and answers from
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
relaunch() { $D terminate > /dev/null; $D launch > "$EV/local-$1-launch.log" 2>&1; c "$1-ready" wait_ready '{"timeout":240}' 260; c "$1-isolate" mic_isolate '{"on":true}'; }

# What this script changes is put back on exit.
restore() {
  c 99-recall set_setting '{"key":"memory.autoRecall","value":true}'
  c 99-wait set_setting '{"key":"memory.longestWait","value":"auto"}'
  c 99-mode set_llm_mode '{"mode":"localOnly"}'
  c 99-erase timeline_erase '{}'
}
trap restore EXIT

$D deploy > "$EV/local-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-llm llm_config '{"maxTokens":160}'
c 00-erase timeline_erase '{}'
# The facts must reach the model through the tool alone: automatic recall off (the setting exists once T03 is in this tree).
c 00-recall set_setting '{"key":"memory.autoRecall","value":false}'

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
c 02-bad memory_tool_run '{"query":"axolotl","from":"last tuesday"}'
ck "$EV/local-02-bad.json" 'r["kind"]=="error" and len(r["text"])>0' "a bad date is an error result the model can read"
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
c 03-wait-small set_setting '{"key":"memory.longestWait","value":0.05}'
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("ok") else 1)' "$EV/local-03-wait-small.json" 2>/dev/null; then
  c 03-small memory_tool_run '{"query":"squirrel feeder seeds"}'
  c 03-large set_setting '{"key":"memory.longestWait","value":600}'
  c 03-big memory_tool_run '{"query":"squirrel feeder seeds"}'
  ck2 "$EV/local-03-small.json" "$EV/local-03-big.json" '(a["bound"] is None or a["tokens"]<=a["bound"]) and (b["bound"] is None or b["tokens"]<=b["bound"]) and b["tokens"]>=a["tokens"]' "the result is within the bound and a longer wait admits at least as much"
  ck "$EV/local-03-small.json" 'r["bound"] is not None and r["tokens"]<=r["bound"]' "with the wait set small the call's result is within it"
else
  echo "NOTE the user's wait setting is not in this tree yet (T03/C01 integrate first): the time-bound step runs after them"
fi

# 4. End to end on the phone: the model asks for the fact with the tool, in its own native format, and answers from the result.
c 04-reset reset_chat '{}'
c 04-turn timeline_turn '{"text":"What did I tell you earlier about the name of my pet axolotl? It is not in this conversation, so look it up."}' 150
c 04-tools tool_state '{}'
c 04-rows timeline_rows '{"last":8}'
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
ck2 "$EV/local-04-window.json" "$EV/local-05-window.json" '[(m["id"],m["role"],m["text"]) for m in a["messages"] if m["role"]!="assistant" or m["text"]]==[(m["id"],m["role"],m["text"]) for m in b["messages"] if m["role"]!="assistant" or m["text"]] and "tool" in [m["role"] for m in b["messages"]]' "the restored window holds the tool step with the same entries as before the relaunch"

restore; trap - EXIT
[ $fail = 0 ] && echo "T04 on-device validation (local): all steps passed" || { echo "T04 on-device validation (local): FAILED"; exit 1; }
