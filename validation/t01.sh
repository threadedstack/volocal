#!/usr/bin/env bash
# covers: Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/MemorySettingsView.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# T01 on-device validation (the saved conversation): turns are saved as rows, the conversation is restored after a
# relaunch and a fact from before the relaunch is still answered, Reset chat empties the window and keeps the rows, a
# reply cut by a barge-in is saved as interrupted, Erase memory (its Settings control) empties every table, and saving
# does not delay the first token (8 turns with saving off and 8 with it on, same session; turns that called knowledge_search are left out, their first word waits for the search).
# A fact question (the moon) makes the model call knowledge_search, so a turn may be user, tool row(s), assistant: the checks read the
# rows by role (turn rows = user and assistant, tool rows only sit between a user and its reply), never a fixed count.
# Evidence -> docs/ai/evidence/T01/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T01"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
# ck2 <a.json> <b.json> <expr over a, b> <label>
ck2() { python3 -I - "$1" "$2" "$3" "$4" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a) if isinstance(a,dict) else a; b=json.load(open(sys.argv[2])); b=b.get("result",b)
ok=bool(eval(sys.argv[3]))
print(("PASS " if ok else "FAIL ")+sys.argv[4]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
relaunch() { $D terminate > /dev/null; $D launch > "$EV/$1-launch.log" 2>&1; c "$1-ready" wait_ready '{"timeout":240}' 260; c "$1-llm" llm_config '{"maxTokens":48}'; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-llm llm_config '{"maxTokens":48}'
c 00-erase timeline_erase '{}'

# 1. The store: SQLite with FTS5, protected until first unlock, part of the backup.
c 01-state timeline_state '{}'
ck "$EV/01-state.json" 'r["open"] and r["fts5"] and r["userVersion"]>=1 and r["turns"]==0 and len(r["sqliteVersion"])>0' "store open, FTS5 present, empty after erase (sqlite_version and fts5 in 01-state.json)"
ck "$EV/01-state.json" 'r.get("protection")=="NSFileProtectionCompleteUntilFirstUserAuthentication" and r.get("excludedFromBackup")!=True' "the file is protected until first unlock and included in the backup"

# 2. Three turns, one planting a fact: every utterance and reply is a row.
c 02-turn1 timeline_turn '{"text":"My dog is called Biscuit and he is seven years old."}' 90
c 02-turn2 timeline_turn '{"text":"What is a good thing to eat for breakfast?"}' 90
c 02-turn3 timeline_turn '{"text":"Tell me one short fact about the moon."}' 90
c 02-rows timeline_rows '{}'
c 02-window timeline_window '{}'
ck "$EV/02-rows.json" '[x["role"] for x in r["rows"] if x["role"]!="tool"]==["user","assistant"]*3 and [x["seq"] for x in r["rows"]]==list(range(r["rows"][0]["seq"],r["rows"][0]["seq"]+len(r["rows"]))) and all(r["rows"][i-1]["role"] in ("user","tool") and r["rows"][i+1]["role"] in ("tool","assistant") for i,x in enumerate(r["rows"]) if x["role"]=="tool")' "rows in order with consecutive seq: (user, assistant) x 3, any tool row sits between a user and its reply"
ck "$EV/02-rows.json" 'all(x.get("route")=="local" and x.get("model") for x in r["rows"] if x["role"]=="assistant") and "Biscuit" in r["rows"][0]["text"]' "reply rows carry route and model; the utterance text is saved"
# A live tool-call message (an assistant message holding the call, no row of its own) is followed by the tool message that answers it.
ck2 "$EV/02-rows.json" "$EV/02-window.json" '[(x["id"],x["seq"],x["role"]) for x in a["rows"]]==[(m["id"],m["seq"],m["role"]) for m in b["messages"] if m["seq"] is not None] and [x["text"] for x in a["rows"] if x["role"]!="tool"]==[m["text"] for m in b["messages"] if m["seq"] is not None and m["role"]!="tool"] and all(m["seq"] is not None or (m["calls"] and b["messages"][i+1]["resultFor"]==m["calls"][0]) for i,m in enumerate(b["messages"]))' "live messages carry the id and seq of their rows"

# 3. Terminate and relaunch: the conversation is back and the fact is answered from it.
relaunch 03
c 03-window timeline_window '{}'
ck2 "$EV/02-window.json" "$EV/03-window.json" 'b["count"]==a["count"] and [(m["id"],m["seq"],m["role"],m["text"]) for m in a["messages"] if m["seq"] is not None]==[(m["id"],m["seq"],m["role"],m["text"]) for m in b["messages"] if m["seq"] is not None] and [(m["role"],len(m["calls"]),m["resultFor"] is None) for m in a["messages"]]==[(m["role"],len(m["calls"]),m["resultFor"] is None) for m in b["messages"]]' "after a relaunch the live history equals the saved turns"
c 03-ask timeline_turn '{"text":"What is my dog called?"}' 90
ck "$EV/03-ask.json" '"biscuit" in r["reply"].lower()' "the fact planted before the relaunch is answered from the restored conversation"
shot T01-restored

# 4. Reset chat: the window is empty now and after a relaunch; the rows stay.
c 04-reset reset_chat '{}'
c 04-window timeline_window '{}'
c 04-rows timeline_rows '{}'
ck "$EV/04-window.json" 'r["count"]==0' "Reset chat empties the live window"
ck2 "$EV/02-rows.json" "$EV/04-rows.json" '[x["role"] for x in b["rows"]].count("reset")==1 and b["rows"][-1]["role"]=="reset" and [x["id"] for x in b["rows"]][:len(a["rows"])]==[x["id"] for x in a["rows"]] and [x["role"] for x in b["rows"] if x["role"] in ("user","assistant")].count("user")==4 and [x["role"] for x in b["rows"] if x["role"] in ("user","assistant")].count("assistant")==4 and b["count"]==len(b["rows"])' "Reset chat writes one marker and deletes nothing: the three first turns are still there, then the dog question, then the marker"
relaunch 04
c 04-window2 timeline_window '{}'
c 04-rows2 timeline_rows '{}'
c 04-state timeline_state '{}'
ck "$EV/04-window2.json" 'r["count"]==0' "after a relaunch the window is still empty"
ck2 "$EV/04-rows.json" "$EV/04-rows2.json" 'a["rows"]==b["rows"]' "every row from before the reset is still saved"
ck "$EV/04-state.json" 'r["writeErrors"]==0' "no write failed"

# 5. A reply cut by a barge-in while it is being generated is saved as interrupted and stays out of the window.
c 05-llm llm_config '{"maxTokens":200}'
c 05-start timeline_turn '{"text":"Tell me a long story about a lighthouse keeper.","until":"firstToken"}' 90
c 05-barge timeline_turn '{"text":"Stop. Just say hello."}' 90
c 05-llm2 llm_config '{"maxTokens":48}'
c 05-rows timeline_rows '{"last":8}'
c 05-window timeline_window '{}'
ck "$EV/05-rows.json" '(lambda T: [x["role"] for x in T]==["user","assistant","user","assistant"] and T[1].get("interrupted")==True and len(T[1]["text"].strip())>0 and not T[3].get("interrupted"))([x for x in r["rows"] if x["role"]!="tool"][-4:])' "the cut reply is saved with the part generated so far, flagged interrupted"
ck2 "$EV/05-rows.json" "$EV/05-window.json" '(lambda T: [m["role"] for m in b["messages"] if not m["calls"] and m["role"]!="tool"]==["user","assistant"] and T[1]["text"] not in [m["text"] for m in b["messages"]] and b["messages"][0]["seq"]==T[0]["seq"])([x for x in a["rows"] if x["role"]!="tool"][-4:])' "the interrupted reply is not in the live window; the merged utterance keeps its first row"

# 5b. A reply from the remote LLM is saved the same way, with its route and model.
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
c 05b-remote set_remote '{"baseURL":"http://100.119.72.125:8080/v1","modelName":"local"}'
c 05b-mode set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}'
c 05b-route reset_route '{}'
c 05b-turn timeline_turn '{"text":"Say the word remote."}' 90
c 05b-rows timeline_rows '{"last":6}'
c 05b-mode2 set_llm_mode '{"mode":"localOnly"}'
c 05b-route2 reset_route '{}'
ck "$EV/05b-rows.json" '[x["role"] for x in r["rows"] if x["role"]!="tool"][-2:]==["user","assistant"] and [x for x in r["rows"] if x["role"]=="assistant"][-1].get("route")=="remote" and [x for x in r["rows"] if x["role"]=="assistant"][-1].get("model")=="local" and len([x for x in r["rows"] if x["role"]=="assistant"][-1]["text"])>0' "a remote reply is saved with route remote and the remote model name"

# 6. Saving does not delay the first token: 8 turns off, 8 on, alternating, each from an empty window.
# Every turn starts from an empty window, so each saved turn is one the window no longer holds: its note would change the memory block of the next
# turn's prompt (whichever arm that is) and that turn would read its whole system part again. The note job is held for the comparison, so the prompt of
# every turn is the same and what is measured is what saving itself costs.
c 06-hold idle_hold '{"jobs":["notes"]}'
Q=("Name a colour." "Name an animal." "Name a fruit." "Name a city." "Name a planet." "Name a metal." "Name a sport." "Name a tree.")
for i in 0 1 2 3 4 5 6 7; do
  for arm in off on; do
    c 06-reset reset_chat '{}'
    if [ $arm = on ]; then c 06-flag timeline_saving '{"on":true}'; else c 06-flag timeline_saving '{"on":false}'; fi
    c "06-$arm-$i" timeline_turn "{\"text\":\"${Q[$i]}\"}" 90
  done
done
c 06-flag timeline_saving '{"on":true}'
c 06-release idle_hold '{"jobs":[]}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys,statistics
ev=sys.argv[1]
def arm(a):
    out=[]
    for i in range(8):
        d=json.load(open(f"{ev}/06-{a}-{i}.json")); r=d.get("result",d)
        if not r.get("toolCalls"): out.append(round(r["firstTokenMs"],1))   # a turn that searched waits for the search before its first word: not what saving could delay
    return out
try:
    off,on=arm("off"),arm("on")
except Exception as e:
    print(f"FAIL first token comparison: {e!r}"); sys.exit(1)
if min(len(off),len(on))<4:
    print(f"FAIL first token comparison: too few turns without a tool call (off {len(off)}, on {len(on)})"); sys.exit(1)
mo,mn=statistics.median(off),statistics.median(on)
json.dump({"offMs":off,"onMs":on,"medianOffMs":mo,"medianOnMs":mn},open(f"{ev}/06-summary.json","w"),indent=1)
ok=mn<=mo+50
print(("PASS " if ok else "FAIL ")+f"first token median: saving on {mn:.0f} ms <= saving off {mo:.0f} ms + 50 ms"); sys.exit(0 if ok else 1)
PY

# 7. Erase memory through its Settings control: every table is empty and so is the conversation.
c 07-open open_settings '{"tab":"memory"}'; sleep 1
c 07-tree ui_tree '{}'
c 07-before timeline_state '{}'
ck2 "$EV/07-tree.json" "$EV/07-before.json" '"memory.erase" in json.dumps(a) and "settings.tab.memory" in json.dumps(a) and b["turns"]>0 and b["statsLine"].startswith(str(b["turns"])+" turns since ")' "the Memory tab shows what is saved and Erase memory"
shot T01-memory-tab
c 07-scroll0 ui_scroll_to '{"id":"memory.erase"}'
c 07-erase ui_action '{"id":"memory.erase"}'; sleep 0.5
c 07-scroll ui_scroll_to '{"id":"memory.erase.cancel"}'; c 07-tree2 ui_tree '{}'
ck "$EV/07-tree2.json" '"memory.erase.confirm" in json.dumps(r) and "memory.erase.cancel" in json.dumps(r)' "Erase memory asks for confirmation"
c 07-confirm ui_action '{"id":"memory.erase.confirm"}'; sleep 2
c 07-state timeline_state '{}'
c 07-window timeline_window '{}'
ck "$EV/07-state.json" 'all(v==0 for v in r["tables"].values()) and r["turns"]==0 and r["writeErrors"]==0' "Erase memory leaves every table empty"
ck "$EV/07-window.json" 'r["count"]==0' "Erase memory empties the conversation"
shot T01-erased
c 07-close close_settings '{}'

[ $fail = 0 ] && echo "T01 PASS" || echo "T01 FAIL"
exit $fail
