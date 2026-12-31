#!/usr/bin/env bash
# covers: Volocal/Tools/KnowledgeTool.swift Volocal/Tools/LookTool.swift Volocal/Tools/NativeToolCalling.swift Volocal/Tools/ToolLoop.swift Volocal/Knowledge Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsKnowledge.swift Volocal/Debug/HarnessCommandsTools.swift VolocalTests/Resources/knowledge-fixture.vkp VolocalTests/Resources/knowledge-fixture-b.vkp VolocalTests/Resources/vision/tortoise.png docs/ai/evidence/K05/tortoise-source.md
# serial-audio
# K05 on-device validation (knowledge_search registered, `look` then `knowledge_search`), Volocal v5 on the phone and on the Mac server.
#   0. The two fixture packs (animals, landmarks) are installed with `knowledge_install` and the Brave key from ~/.config/tdsk is set through the harness.
#   1. A fact question the packs cover returns `web` online (live Brave) and `offline` with results with the network cut (OfflineGuard); a question no
#      installed pack covers returns `{"source": "offline", "results": []}` with the network cut; with the network cut `knowledge_search` is still on offer.
#   2. One fact question as a turn: the model calls `knowledge_search`, the result reaches it and the reply says what the result says. Then the same
#      turn with the remote model answering (Mac server, llama.cpp, model `local`), with the same expectations.
#   3. The contract's check 4: a photo of a tortoise is the camera's source, "How long do these live?": `look`, then `knowledge_search`, then one
#      spoken reply. Then the same turn with the remote model answering, with the same expectations.
#   4. The checks of plan section 10 (c03-budget, t04, t04-remote, v04, v06) have `VoicePipeline.swift` and `LookTool.swift` in their closures, so
#      `scripts/validate-changed.sh` runs them in the same batch as this script; this script does not run them a second time.
# The key is never printed and never written into the repo. On exit the run puts back the network, the note job, the camera mode, position and source, the
# automatic recall setting, the LLM mode, the remote address and model name, the sampling settings, the persona, the Brave key, the packs it installed, and
# erases the saved turns (as t04.sh does). The projector stays loaded and the selected model is the default, as v04.sh leaves them.
# Evidence -> docs/ai/evidence/K05/run/ (each turn: the query, the result line, the reply and the position in the chat).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/K05/run"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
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
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
sset() { local n="$1"; c "$n" set_setting "$2"; python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") else 1)' "$EV/$n.json" && echo "PASS set_setting $2" || { echo "FAIL set_setting $2 ($(head -c 200 "$EV/$n.json"))"; fail=1; }; }
realkey() { python3 -I - <<'PY'
import glob, json, os, re
for f in sorted(glob.glob(os.path.expanduser("~/.config/tdsk/*.yaml"))):
    m = re.search(r"^\s*(BRAVE[A-Z_]*)\s*:\s*['\"]?([^'\"\s#]+)", open(f).read(), re.M)
    if m: print(json.dumps({"key": m.group(2)})); break
PY
}
# val <evidence name> <python expression over r>: the value as JSON text.
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print(json.dumps(eval(sys.argv[2])))" "$EV/$1.json" "$2" 2>/dev/null; }

# What this script changes is read first and put back on exit.
KEY0=""; MODE=""; CAMMODE=""; CAMPOS=""; REMOTE0=""; RECALL0=""; PERSONA0=""; LLM0=""; INSTALLED=""; CHANGED=0
restore() {
  c 99-net set_network '{"offline":false}'
  c 99-hold idle_hold '{"jobs":[]}'
  c 99-debug tool_debug '{"look":false}'
  c 99-source camera_source '{}'
  [ -n "$CAMPOS" ] && c 99-campos set_setting "{\"key\":\"camera.position\",\"value\":\"$CAMPOS\"}"
  [ -n "$CAMMODE" ] && c 99-camera set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"
  [ -n "$RECALL0" ] && c 99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  [ -n "$MODE" ] && c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  [ -n "$REMOTE0" ] && c 99-remote set_remote "$REMOTE0"
  [ -n "$LLM0" ] && c 99-llm llm_config "$LLM0"
  [ -n "$PERSONA0" ] && c 99-persona set_persona "{\"id\":\"$PERSONA0\"}"
  for id in $INSTALLED; do c "99-remove-$id" knowledge_remove "{\"id\":\"$id\"}"; done
  if [ -z "$KEY0" ]; then :   # the key was never read (the run stopped before): it is left alone
  elif [ "$KEY0" = "true" ]; then
    K=$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]) if sys.argv[1] else {}; print(json.dumps({"key":d.get("key",""),"web":""}))' "$(realkey)")
    c 99-key knowledge_run "$K"
  else c 99-key knowledge_run '{"key":"","web":""}'; fi
  rm -f "$ROOT"/build/harness-tmp/*.json
  [ "$CHANGED" = 1 ] && c 99-erase timeline_erase '{}'
}
trap restore EXIT

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
c 00-model select_model "{\"id\":\"$DEF\"}" 240   # the decisions are calibrated for Volocal v5
c 00-ready2 wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'

# The phone as it is is read before anything changes.
c 00-state0 state '{}'
c 00-llm0 llm_config '{}'
c 00-settings0 get_settings '{}'
MODE=$(val 00-settings0 "r['llm']['mode']" | tr -d '"')
CAMMODE=$(val 00-state0 "r['settings']['camera']['mode']" | tr -d '"')
CAMPOS=$(val 00-state0 "r['settings']['camera']['position']" | tr -d '"')
REMOTE0=$(val 00-settings0 "{'baseURL':r['llm']['remote']['baseURL'],'modelName':r['llm']['remote']['modelName']}")
RECALL0=$(val 00-state0 "r['settings']['memory']['autoRecall']")
PERSONA0=$(val 00-state0 "r['persona']['activeID']" | tr -d '"')
LLM0=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print(json.dumps({"maxTokens":r["maxTokens"],"greedy":False}))' "$EV/00-llm0.json" 2>/dev/null)
c 00-key0 knowledge_run '{}'
KEY0=$(val 00-key0 "r['keySet']")
if [ -z "$MODE" ] || [ -z "$CAMMODE" ] || [ -z "$CAMPOS" ] || [ -z "$REMOTE0" ] || [ -z "$RECALL0" ] || [ -z "$PERSONA0" ] || [ -z "$LLM0" ] || [ -z "$KEY0" ]; then
  echo "FAIL could not read the phone's settings before changing them"; KEY0=""; MODE=""; CAMMODE=""; CAMPOS=""; REMOTE0=""; RECALL0=""; PERSONA0=""; LLM0=""; exit 1
fi
CHANGED=1

# Isolated from the phone's state: no memory, no note job, no automatic recall, the Default persona, greedy replies.
c 00-hold idle_hold '{"jobs":["notes"]}'
c 00-erase timeline_erase '{}'
sset 00-recall '{"key":"memory.autoRecall","value":false}'
c 00-persona set_persona '{"name":"Default"}'
c 00-llm llm_config '{"maxTokens":200,"greedy":true}'
c 00-net set_network '{"offline":false,"reset":true}'

# 0. The fixture packs and the key.
c 00-packs0 knowledge_packs '{}'
for f in knowledge-fixture knowledge-fixture-b; do
  if [ "$(val 00-packs0 "any(p['id']=='$f' for p in r['packs'])")" = "true" ]; then echo "the pack $f is already installed"; continue; fi
  $D put "VolocalTests/Resources/$f.vkp" "Documents/$f.vkp" > /dev/null || { echo "FAIL put $f"; fail=1; continue; }
  c "00-install-$f" knowledge_install "{\"file\":\"$f.vkp\"}" 240
  ck "$EV/00-install-$f.json" 'r["pack"]["state"]=="ready"' "the pack $f is installed"
  INSTALLED="$INSTALLED $f"
done
KEYJSON=$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1] or "{}"); print(json.dumps({"key":d["key"],"web":""}) if d.get("key") else "")' "$(realkey)")
if [ -z "$KEYJSON" ]; then echo "FAIL no BRAVE key in ~/.config/tdsk"; exit 1; fi
c 00-key knowledge_run "$KEYJSON"; rm -f "$ROOT"/build/harness-tmp/*.json
ck "$EV/00-key.json" 'r["keySet"] and not r["endpointOverridden"]' "the key is set and the address is Brave's"
c 00-model-state state '{}'
ck "$EV/00-model-state.json" 'r["llm"]["backend"]=="local"' "the phone runs its local model (Volocal v5)"

# 1. The tool on the phone, with no model turn.
Q="How long do tortoises live?"
c 01-web knowledge_run "{\"query\":\"$Q\"}" 60
ck "$EV/01-web.json" 'r["kind"]=="ok" and r["text"].startswith("{\"source\": \"web\", \"results\": [{") and r["webAttempts"]==1' "a fact question the packs cover returns web, online"
c 01-cut set_network '{"offline":true}'
c 01-off knowledge_run "{\"query\":\"$Q\"}" 60
ck "$EV/01-off.json" 'r["kind"]=="ok" and r["text"].startswith("{\"source\": \"offline\", \"results\": [{") and "150" in r["text"] and r["webAttempts"]==0' "the same question with the network cut returns offline results from the pack"
c 01-none knowledge_run '{"query":"What is the population of the town of Zorblax Quimbleton on Mars?"}' 60
ck "$EV/01-none.json" 'r["kind"]=="ok" and r["text"]=="{\"source\": \"offline\", \"results\": []}"' "a question no installed pack covers returns an empty offline list with the network cut"
c 01-offered tool_state '{}'
ck "$EV/01-offered.json" '"knowledge_search" in r["enabled"]' "with the network cut the tools on offer still include knowledge_search"
c 01-back set_network '{"offline":false}'

# A turn: reset, ask, then the steps and rows of the turn. The evidence file <name>-observed.json keeps the query, the result line, the reply and the position.
turn() {
  local n="$1" text="$2"
  c "$n-reset" reset_chat '{}'
  c "$n-turn" timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$text")" 180
  c "$n-tools" tool_state '{}'
  c "$n-rows" timeline_rows '{"last":10}'
  c "$n-state" state '{}'
  python3 -I - "$EV" "$n" "$text" <<'PY'
import json,sys
ev,n,text=sys.argv[1:4]
def r(k): d=json.load(open(f"{ev}/{n}-{k}.json")); return d.get("result",d)
steps=r("tools")["lastSteps"]
out={"position":"first message of the chat (reset before the turn)","user":text,
     "calls":[s["calls"] for s in steps],"results":[[x["text"] for x in s["results"]] for s in steps],"reply":r("turn")["reply"],
     "backend":r("state")["llm"]["backend"]}
json.dump(out,open(f"{ev}/{n}-observed.json","w"),indent=1)
print(f"OBSERVED {n}: calls={out['calls']} reply={out['reply'][:160]!r}")
PY
}
# The reply says what the result says: the reply shares with the result a numeric token with 2 or more significant digits (decimals whole), or an integer part of 2 or more digits.
answers() {
  python3 -I - "$EV/$1-tools.json" "$EV/$1-turn.json" <<'PY' || fail=1
import json,re,sys
t=json.load(open(sys.argv[1])); t=t.get("result",t); reply=json.load(open(sys.argv[2])); reply=reply.get("result",reply)["reply"]
res=[x["text"] or "" for s in t["lastSteps"] for x in s["results"] if x["name"]=="knowledge_search"]
toks=lambda s: [n.replace(",","") for n in re.findall(r"\d[\d,]*(?:\.\d+)?",s)]
whole=lambda s: {n for n in toks(s) if len(n.replace(".","").lstrip("0"))>=2}   # a numeric token with 2 or more significant digits, decimals whole
integer=lambda s: {n.split(".")[0] for n in toks(s) if len(n.split(".")[0])>=2}   # the integer part, when it has 2 or more digits
num=lambda s: whole(s)|integer(s)
r=" ".join(res); ok=bool(res) and bool((whole(r) & whole(reply)) or (integer(r) & integer(reply)))
print(("PASS " if ok else "FAIL ")+f"the reply says what the result says (numbers of the result {sorted(num(' '.join(res)))[:6]}, of the reply {sorted(num(reply))})"); sys.exit(0 if ok else 1)
PY
}
# The tool part of a fact turn: the model called knowledge_search, with a result that holds passages, and the reply came after it.
factturn() {
  local n="$1" backend="$2"
  ck "$EV/$n-state.json" "r['llm']['backend']=='$backend'" "the turn ran on the $backend path"
  ck "$EV/$n-tools.json" 'any("knowledge_search" in s["calls"] for s in r["lastSteps"])' "the model called knowledge_search"
  ck "$EV/$n-tools.json" 'any(x["name"]=="knowledge_search" and x["kind"]=="ok" and "\"results\": [{" in (x["text"] or "") for s in r["lastSteps"] for x in s["results"])' "the result reached the model with passages in it"
  ck "$EV/$n-turn.json" 'len(r["reply"].strip())>0' "there is a spoken reply"
  answers "$n"
}

# 2. A fact question as a turn, local then remote.
Q2="How tall is Mount Everest?"
sset 02-camoff '{"key":"camera.mode","value":"off"}'
turn 02-local "$Q2"
factturn 02-local local
c 02-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
c 02-mode set_llm_mode '{"mode":"remoteOnly"}'
turn 02-remote "$Q2"
factturn 02-remote remote
c 02-mode-back set_llm_mode '{"mode":"localOnly"}'

# 3. `look`, then `knowledge_search`, then one spoken reply: the tortoise photo is the camera's source.
PROJ=mmproj-Qwen_Qwen3.5-2B-f16.gguf
PROJ_REL="models/hf/bartowski/Qwen_Qwen3.5-2B-GGUF/$PROJ"
$D put "VolocalTests/Resources/vision/tortoise.png" "Documents/harness/vision/tortoise.png" > /dev/null
if ! $D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/03-vision.json" 2>&1; then
  MMPROJ_LOCAL="${VOLOCAL_MMPROJ:-$HOME/.cache/volocal-mac/$PROJ}"
  [ -f "$MMPROJ_LOCAL" ] || { echo "FAIL the projector is not on the phone or on the Mac"; exit 1; }
  $D put "$MMPROJ_LOCAL" "Documents/$PROJ_REL" > /dev/null
  $D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/03-vision.json" 2>&1 || { echo "FAIL vision_load"; exit 1; }
fi
c 03-debug tool_debug '{"look":true}'
c 03-camera camera '{"force":true,"mode":"onRequest","position":"front"}'
ck "$EV/03-camera.json" 'r["settled"] and r["running"]' "the camera session runs (on request)"
c 03-source camera_source '{"files":["tortoise.png"]}'
Q3="How long do these live?"
lookturn() {
  local n="$1" backend="$2"
  ck "$EV/$n-state.json" "r['llm']['backend']=='$backend'" "the turn ran on the $backend path"
  python3 -I - "$EV/$n-tools.json" "$EV/$n-rows.json" "$EV/$n-turn.json" <<'PY' || fail=1
import json,sys
def j(p): d=json.load(open(p)); return d.get("result",d)
t=j(sys.argv[1]); rows=j(sys.argv[2])["rows"]; reply=j(sys.argv[3])["reply"]
calls=[c for s in t["lastSteps"] for c in s["calls"]]
u=max(i for i,x in enumerate(rows) if x["role"]=="user"); seg=rows[u:]
tools=[x.get("tool") for x in seg[1:-1]]
spoken=[x for x in seg[1:] if x["role"]=="assistant"]
ok=calls[:2]==["look","knowledge_search"] and tools[:2]==["look","knowledge_search"] and all(x["role"]=="tool" for x in seg[1:-1]) and len(spoken)==1 and seg[-1]["role"]=="assistant" and len(reply.strip())>0
print(("PASS " if ok else "FAIL ")+f"look, then knowledge_search, then one spoken reply (calls {calls}, rows {[x['role'] for x in seg]})"); sys.exit(0 if ok else 1)
PY
  ck "$EV/$n-tools.json" 'any(x["name"]=="knowledge_search" and x["kind"]=="ok" for s in r["lastSteps"] for x in s["results"])' "the knowledge_search result reached the model"
}
turn 03-local "$Q3"
lookturn 03-local local
c 03-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
c 03-mode set_llm_mode '{"mode":"remoteOnly"}'
turn 03-remote "$Q3"
lookturn 03-remote remote

restore; trap - EXIT
[ $fail = 0 ] && echo "K05 on-device validation: all steps passed" || { echo "K05 on-device validation: FAILED"; exit 1; }
