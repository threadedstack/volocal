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
c settings0 get_settings; c cfg0 llm_config '{}'
PARSED="$(python3 -I - "$EV/remote-lookup-settings0.json" "$EV/remote-lookup-cfg0.json" <<'PY'
import json,sys
st=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
f=st["activeModelID"]
print("MODE0=%s CAM0=%s RECALL0=%s MODEL0=%s AUTO0=%s" % (st["llm"]["mode"], st["camera"]["mode"], "true" if st["memory"]["autoRecall"] else "false", f,
      "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
print("REMOTE0='%s'" % json.dumps(st["llm"]["remote"]))
print("WAIT0=%s" % json.dumps(st.get("memory",{}).get("longestWaitSeconds") or "auto"))
print("GREEDY0=%s" % ("true" if (lambda d:d.get("result",d))(json.load(open(sys.argv[2])))["temperature"]==0 else "false"))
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
    $D cmd set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}" >/dev/null 2>&1
    [ "$GREEDY0" = true ] || $D cmd llm_config '{"greedy":false}' >/dev/null 2>&1   # sampling back as the first llm_config read it
  fi
  exit $rc
}
trap restore EXIT
SAVED=1
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
$D cmd llm_config '{"greedy":true}' >/dev/null   # replies are read for a fact, as t03 does
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
c win0 budget_state '{"refresh":true}'
ckr win0 'r["path"]=="remote" and r["windowSource"]=="server"' "the remote window is the one the server reports ($(jr win0 'r["n"]'))"

# 1. The fact in the first exchange, its note and fact line written by the remote model; the window filled and a step started.
# The exchange is long enough that its note and its fact line together are shorter than it (4.3): a 37-token exchange got a 33-token note from the remote model and no room for a fact line.
# The planted exchange and the questions share a name the term rule of the gate accepts (4.10: a query term the row's text matches that the embedding model's tokenizer splits
# into several pieces; 'Quillfeather' is qui ##ll ##fe ##ath ##er in bge-small-en-v1.5's vocabulary, 'locker' and 'number' are one piece each): T03 plants its facts the same way.
turn p1 "My locker number at the Quillfeather gym is 4417, please remember it. I keep my blue gym bag, a spare umbrella and my bicycle lock in it, and I use it every morning before class."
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
# What the cut must leave room for, measured by the app: the planted rows as a tool result, with the window empty and no block shown (so nothing excludes them).
$D cmd reset_chat >/dev/null
c tool0 memory_tool_run '{"query":"locker","limit":5}'
EXCH="$(python3 -I - "$EV/remote-lookup-win0.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
print(r["H"]//(2*60)+2)
PY
)"
# The earlier exchanges are natural lines (scripts/fixtures/recall-seed.py, without the one that holds a number like the planted one): generated passages left
# the planted rows and the (i) exchange as four rows of one cluster over 58 alike rows, and the gate's gap after the best row was 0.90 against its cut 3.15.
SEEDARGS="$(python3 -I - <<'PY'
import json
src=open("scripts/fixtures/recall-seed.py").read()
ns={}
exec(src[src.index("PAIRS = ["):src.index("# The questions of the turns in t03.sh")],ns)
print(json.dumps({"pairs":[list(p) for p in ns["PAIRS"] if "4471" not in p[0]]}))
PY
)"
c seed bg_seed "$SEEDARGS"
ckr seed 'r.get("exchanges",0)>=2' "the history was seeded with natural exchanges ($(jr seed 'r.get("exchanges",0)') exchanges; a build older than bg_seed pairs seeds none)"
c cn compact_now '{"wait":420}' 460
ckr cn 'r.get("coveredThrough",-1)>=r.get("needed",1<<60)' "the step was started with every note it needs written ($(jr cn 'r.get("how", r.get("error"))'))"

# 2. (i) Recall on, the block shows the note and the fact line.
turn i1 "What is my locker number at the Quillfeather gym?"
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

# 3. The block is cut by the 4.2 order (every note, summary and then the oldest fact lines go first). The (i) exchange said the number itself, so it is put
# outside the window (Reset chat) and noted first: its note and fact line are then older than the lines written below and go with the planted ones.
# After them a long fact line, then short filler lines up to the room of the block less half of the long line: the cut stops with the long line removed, and
# the room it held (more than the recall block and a tool result need) is left over. The lines are written with the harness's `timeline_seed`: no exchange
# is noted through the model for the cut.
$D cmd reset_chat >/dev/null
c ts1 timeline_state; LAST1="$(jr ts1 'r["nextSeq"]-1')"
# Two neutral exchanges with recall off (a recall block would make the replies say the number): the window the preview reads, and a step to move one out.
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
turn h1 "Say hello in one short sentence."
turn h2 "Say good day in one short sentence."
for _ in $(seq 1 30); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms1 memory_state
  python3 -I - "$EV/remote-lookup-ms1.json" "$LAST1" <<'PY' && break
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-1 else 1)
PY
done
ckr ms1 'r["coveredThrough"]>=int("'"$LAST1"'")-1' "the (i) exchange was noted before the lines are written"
python3 -I - > "$EV/remote-lookup-big.json" <<'PY'
import json
words=" ".join("filler%d"%i for i in range(400))
print(json.dumps({"turns":[{"role":"user","text":"A line for the long fact."},{"role":"assistant","text":"Noted."}],"facts":[{"text":"Filler line "+words,"turn":0}],"reset":False}))
PY
$D cmd timeline_seed "$(cat "$EV/remote-lookup-big.json")" 120 > "$EV/remote-lookup-bigres.json" 2>&1
fillfile() {   # $1 first line number, $2 count
python3 -I - "$1" "$2" <<'PY'
import json,sys
a,k=int(sys.argv[1]),int(sys.argv[2])
words="amber birch cedar delta ember fjord grove heron islet juniper kelp lagoon meadow nectar orchid pebble quartz ridge sorrel tundra umber valley willow yarrow zephyr".split()
facts=[{"text":"filler fact %s %s %s"%(words[i%25],words[(i//25)%25],words[(i//625)%25]),"turn":0} for i in range(a,a+k)]
print(json.dumps({"turns":[{"role":"user","text":"A line for the filler facts."},{"role":"assistant","text":"Noted."}],"facts":facts,"reset":False}))
PY
}
c pre00 memory_state '{"preview":true}'   # the block before the filler lines: its size is what the app counts, line by line, from here
fillfile 0 40 > "$EV/remote-lookup-fill.json"
$D cmd timeline_seed "$(cat "$EV/remote-lookup-fill.json")" 120 > "$EV/remote-lookup-fillres.json" 2>&1
c pre0 memory_state '{"preview":true}'
MORE="$(python3 -I - "$EV/remote-lookup-pre00.json" "$EV/remote-lookup-pre0.json" "$EV/remote-lookup-tool0.json" <<'PY'
import json,sys,math
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
r0,r1,tool=ld(sys.argv[1]),ld(sys.argv[2]),ld(sys.argv[3])
b=r1["budget"]
# What the block may take: the window less system, rules, tools, template tokens and reply reserve, less the question about to be asked (twenty tokens).
allowed=b["n"]-b["sys"]-b["rul"]-b["tools"]-b["T"]-b["R"]-20
# What a filler line costs the block, as the app counts the block of the request (its own tokens, not the lines counted one by one with the local tokenizer: the
# block of a request is larger than that sum).
per=(r1["preview"]["tokens"]-r0["preview"]["tokens"])/40
# The room left after the cut is what the planted rows need twice, as a recall block and as a tool result (the tokens the app measured for the planted rows as a
# tool result, before anything was written), and a margin for the lines of header of the block.
left=2*tool["tokens"]+40
assert per>0
print(max(0, math.floor((allowed-left)/per)-40))
PY
)"
fillfile 40 "$MORE" > "$EV/remote-lookup-fill2.json"
$D cmd timeline_seed "$(cat "$EV/remote-lookup-fill2.json")" 120 > "$EV/remote-lookup-fillres2.json" 2>&1
c pre memory_state '{"preview":true}'
CUT=0
python3 -I - "$EV/remote-lookup-pre.json" <<'PY' && CUT=1
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
p=r.get("preview",{})
# The text of what the block shows (the ids are UUIDs, which can hold the digits by chance).
shown=[e["text"] for e in p.get("entries",[])]+[f["text"] for f in p.get("facts",[])]
sys.exit(0 if not any("4417" in t for t in shown) else 1)
PY
ckr pre '"'"$CUT"'"=="1"' "the next request's memory block holds neither the note nor the fact line (the 4.2 order cut them)"
# The room the planted rows need (twice what the tool returned for them) is there: the window less what the block of the request takes.
NEED="$(jr tool0 '2*r["tokens"]')"
python3 -I - "$EV/remote-lookup-pre.json" "$NEED" <<'PY' || fail=1
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1]))); b=r["budget"]; need=int(sys.argv[2])
room=b["n"]-b["sys"]-b["rul"]-b["tools"]-b["T"]-b["R"]-20-r["preview"]["tokens"]
print(("PASS " if room>=need else "FAIL ")+"the cut block leaves the room recall and the tool need (%d tokens left, %d needed)"%(room,need))
sys.exit(0 if room>=need else 1)
PY
# The wait the user accepts bounds what is read before the reply (plan 4.10): the check sets one that does not cut the planted rows, as t03 does.
$D cmd set_setting '{"key":"memory.longestWaitSeconds","value":60}' >/dev/null
# The block of a request is kept while the window starts at the same exchange (the server's prefix cache holds); a step builds it again over what is saved now.
c cn2 compact_now '{"wait":180}' 220
c cn2s memory_state
ckr cn2 'r.get("coveredThrough",-1)>=r.get("needed",1<<60)' "the step was started with every note it needs written ($(jr cn2 'r.get("how", r.get("error"))'); passes ended: $(jr cn2s 'r["noteJob"]["exits"]'), rejections $(jr cn2s 'r["noteJob"]["rejections"]'))"
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
c rp recall_probe '{"text":"What is my locker number at the Quillfeather gym?","survey":5}'
ckr rp 'r["passed"]>=1 and len(r["termRows"])>=1' "(iii) the recall gate passes the planted rows for this question (rows searched $(jr rp 'r["rowsSearched"]'), passed $(jr rp 'r["passed"]'), term rows $(jr rp 'r["termRows"]'), gap $(jr rp 'r.get("gap")') against the cut $(jr rp 'r["cut"]'))"
ckr rp 'r["freeCells"]>=int("'"$NEED"'") and r["ceiling"]>=int("'"$NEED"'")' "(iii) the recall block has the room it needs before the question is asked (free cells $(jr rp 'r["freeCells"]'), ceiling $(jr rp 'r["ceiling"]') tokens, needed $NEED)"
turn iii1 "What is my locker number at the Quillfeather gym?"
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
$D cmd reset_chat >/dev/null   # the (iii) reply said the number: no raw turn of the window may hold it
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
turn ii1 "Which number did I give you for my locker at the Quillfeather gym? Look it up in your memory."
c bii last_remote_body '{}'
# What the tool does with the query the model asked, in the state the model asked it in: the hits, the bound and the gate on that query.
QTOOL="$(python3 -I - "$EV/remote-lookup-bii.json" <<'PY'
import json,sys
b=json.loads((lambda d:d.get("result",d))(json.load(open(sys.argv[1])))["body"])
calls=[json.loads(c["function"]["arguments"])["query"] for m in b["messages"] for c in m.get("tool_calls",[])]
print(calls[-1] if calls else "locker number")
PY
)"
c toolq memory_tool_run "{\"query\":\"$QTOOL\"}"
c toolb memory_tool_bounds
c rpq recall_probe "{\"text\":\"$QTOOL\",\"survey\":5}"
echo "   (ii) the tool replayed on \"$QTOOL\": $(jr toolq 'r["kind"]') $(jr toolq 'r["tokens"]') tokens, bound $(jr toolb 'r["bound"]'); the gate: rows searched $(jr rpq 'r["rowsSearched"]'), passed $(jr rpq 'r["passed"]'), term rows $(jr rpq 'r["termRows"]'), free cells $(jr rpq 'r["freeCells"]')"
c rowsii timeline_rows '{"last":8}'
ckr rowsii 'any(x["role"]=="tool" and x.get("tool")=="search_memory" for x in r["rows"][max(i for i,y in enumerate(r["rows"]) if y["role"]=="user" and y["text"].startswith("Which number")):])' "(ii) the model called search_memory (a tool row of the exchange)"
python3 -I - "$EV/remote-lookup-rowsii.json" "$EV/remote-lookup-bii.json" <<'PY'
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
rows=ld(sys.argv[1])["rows"]; body=json.loads(ld(sys.argv[2])["body"])
print("   (ii) raw replies of the exchange:", [x.get("raw") for x in rows[-1:]], "| tool rows:", [x["text"][:80] for x in rows if x["role"]=="tool"][-1:])
print("   (ii) request tools:", [t["function"]["name"] for t in body.get("tools",[])], "| last messages:", [(m["role"], str(m.get("content"))[:80], [c["function"]["arguments"] for c in m.get("tool_calls",[])]) for m in body["messages"][-3:]])
PY
ckr ii1 '"4417" in r["reply"]' "(ii) the reply uses the fact the tool returned"
exit $fail
