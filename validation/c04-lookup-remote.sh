#!/usr/bin/env bash
# C04 lookup after compaction on the remote path: the three-way lookup of validation/c04-lookup.sh with the Mac's llama-server answering, at the window it reports.
# A fact said only in the first, moved-out exchange is asked about three ways:
#   (i)   recall on, the memory block showing its note and fact line: the reply uses the fact and the request the server received holds it once, in the system
#         message's memory block, and in no recall block and no other message;
#   (iii) the memory block cut by the 4.2 order (oldest notes first, then oldest facts): later exchanges and their notes are added until `memory_state`
#         `preview` shows neither the note nor the fact line; recall on: the fact comes from the raw turn, once, in the recall block;
#   (ii)  recall off, the tool on, the block still cut: the model calls `search_memory` (the OpenAI tool format) and the reply uses the fact.
# covers: Volocal/LLM/RemoteHistoryCut.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMManager.swift Volocal/LLM/ContextAssembler.swift Volocal/LLM/LocalLlamaProvider+Memory.swift
# covers: Volocal/LLM/NoteWriters.swift Volocal/Memory/MemoryBlock.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/RecallBlock.swift Volocal/Tools/MemoryTool.swift
# covers: Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Debug/HarnessCommandsCompact.swift scripts/mac-llm-server.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet. Evidence -> docs/ai/evidence/C04/remote-lookup-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C04"; mkdir -p "$EV"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
. scripts/c01-lib.sh
c() { local n="$1"; shift; $D cmd "$@" > "$EV/remote-lookup-$n.json" 2>&1; }
ckr() { ck "$EV/remote-lookup-$1.json" "$2" "$3"; }
jr() { python3 -I - "$EV/remote-lookup-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":120}" 140; }
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer"; exit 1; }
# The build (and its bundled C01 calibration) is installed by c01@0-install; this check fails unless the phone still runs it.
. scripts/c01-install-check.sh
c01_require_install 
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c settings0 get_settings
PARSED="$(python3 -I - "$EV/remote-lookup-settings0.json" <<'PY'
import json,sys
st=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
f=st["activeModelID"]
print("MODE0=%s CAM0=%s RECALL0=%s MODEL0=%s AUTO0=%s" % (st["llm"]["mode"], st["camera"]["mode"], "true" if st["memory"]["autoRecall"] else "false", f,
      "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
print("REMOTE0='%s'" % json.dumps(st["llm"]["remote"]))
PY
)" || { echo "FAIL cannot read the settings to put back"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd set_remote "$REMOTE0" >/dev/null 2>&1; $D cmd set_llm_mode "{\"mode\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":$AUTO0}" >/dev/null 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
c win0 budget_state '{"refresh":true}'
ckr win0 'r["path"]=="remote" and r["windowSource"]=="server"' "the remote window is the one the server reports ($(jr win0 'r["n"]'))"

# 1. The fact in the first exchange, its note and fact line written by the remote model; the window filled and a step started.
turn p1 "My locker number is 4417, please remember it."
c ts0 timeline_state; LAST="$(jr ts0 'r["nextSeq"]-1')"
for _ in $(seq 1 30); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms0 memory_state
  python3 -I - "$EV/remote-lookup-ms0.json" "$LAST" <<'PY' && break
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-1 and r["facts"]>=1 else 1)
PY
done
ckr ms0 'r["notes"]>=1 and r["facts"]>=1' "the note and the fact line of the first exchange were written"
EXCH="$(python3 -I - "$EV/remote-lookup-win0.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
print(r["H"]//(2*60)+2)
PY
)"
c seed bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60}"
c cn compact_now '{"wait":420}' 460
ckr cn 'r["coveredThrough"]>=r["needed"]' "the step was started with every note it needs written ($(jr cn 'r["how"]'))"

# 2. (i) Recall on, the block shows the note and the fact line.
turn i1 "What is my locker number?"
c b1 last_remote_body '{}'
python3 -I - "$EV/remote-lookup-i1.json" "$EV/remote-lookup-b1.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
q,b=ld(sys.argv[1]),ld(sys.argv[2])
msgs=json.loads(b["body"])["messages"]
sysmsg=msgs[0]["content"]; others=[m["content"] if isinstance(m["content"],str) else json.dumps(m["content"]) for m in msgs[1:]]
blocks_in_system=sysmsg.count("4417")
recall_blocks=sum(1 for m in others if "[Facts you remember about the user" in m and "4417" in m.split("[End of memory]")[0])
raw=sum(m.count("4417") for m in others if "What is my locker number" not in m)
ok=True
def gate(n,c,d=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+n+(" "+d if d else ""))
gate("(i) the reply uses the fact","4417" in q["reply"])
gate("(i) the request holds the fact in the system message's memory block, in no recall block and in no raw turn",blocks_in_system>=1 and recall_blocks==0 and raw==0,"(system %d, recall %d, raw %d)"%(blocks_in_system,recall_blocks,raw))
sys.exit(0 if ok else 1)
PY

# 3. The block is cut by the 4.2 order (every note, summary and then the oldest fact lines go first): fact lines are added after the planted ones until the
# facts alone fill the room of the block (the line count comes from the preview's own room and the least a five-word line costs), so the note, its summaries and the oldest fact lines (the planted one and the one the assistant's reply made) go.
# The lines are written with the harness's `timeline_seed` (two rows to say they came from, no reset of the chat): no exchange is noted through the model.
c pre0 memory_state
FILL="$(python3 -I - "$EV/remote-lookup-pre0.json" <<'PY'
import json,sys,math
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
b=r["budget"]
# What the block may take (the terms of the preview: window less system, rules, tools, template tokens and reply reserve, less the newest exchange).
allowed=b["n"]-b["sys"]-b["rul"]-b["tools"]-b["T"]-b["R"]-r["newestExchange"]
# A filler line has five words, so it costs at least five tokens: this many lines alone fill the room, and every note and older fact line is cut.
print(math.ceil(allowed/5)+1)
PY
)"
python3 -I - "$FILL" > "$EV/remote-lookup-fill.json" <<'PY'
import json,sys
k=int(sys.argv[1])
words="amber birch cedar delta ember fjord grove heron islet juniper kelp lagoon meadow nectar orchid pebble quartz ridge sorrel tundra umber valley willow yarrow zephyr".split()
facts=[{"text":"filler fact %s %s %s"%(words[i%25],words[(i//25)%25],words[(i//625)%25]),"turn":0} for i in range(k)]
print(json.dumps({"turns":[{"role":"user","text":"A line for the filler facts."},{"role":"assistant","text":"Noted."}],"facts":facts,"reset":False}))
PY
$D cmd timeline_seed "$(cat "$EV/remote-lookup-fill.json")" 120 > "$EV/remote-lookup-fillres.json" 2>&1
c pre memory_state '{"preview":true}'
CUT=0
python3 -I - "$EV/remote-lookup-pre.json" <<'PY' && CUT=1
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
p=r.get("preview",{})
sys.exit(0 if "4417" not in json.dumps(p.get("entries",[])) and "4417" not in json.dumps(p.get("facts",[])) else 1)
PY
ckr pre '"'"$CUT"'"=="1"' "the next request's memory block holds neither the note nor the fact line (the 4.2 order cut them)"
turn iii1 "What is my locker number again?"
c b3 last_remote_body '{}'
python3 -I - "$EV/remote-lookup-iii1.json" "$EV/remote-lookup-b3.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
q,b=ld(sys.argv[1]),ld(sys.argv[2])
msgs=json.loads(b["body"])["messages"]
sysmsg=msgs[0]["content"]; others=[m["content"] if isinstance(m["content"],str) else json.dumps(m["content"]) for m in msgs[1:]]
recall=[m for m in others if "[Facts you remember about the user" in m and "4417" in m]
ok=True
def gate(n,c,d=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+n+(" "+d if d else ""))
gate("(iii) the reply uses the fact from the raw turn","4417" in q["reply"])
gate("(iii) the fact is in the recall block and not in the system message",len(recall)>=1 and "4417" not in sysmsg)
sys.exit(0 if ok else 1)
PY

# 4. (ii) Recall off, the tool on: the model calls search_memory and uses the fact.
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
turn ii1 "Which number did I give you for my locker? Look it up in your memory."
c rowsii timeline_rows '{"last":8}'
ckr rowsii 'any(x["role"]=="tool" and x.get("tool")=="search_memory" for x in r["rows"])' "(ii) the model called search_memory (a tool row of the exchange)"
ckr ii1 '"4417" in r["reply"]' "(ii) the reply uses the fact the tool returned"
exit $fail
