#!/usr/bin/env bash
# C04 lookup after compaction (context plan 4.4, 4.9, 4.11), local path, one model per invocation, two loads. At a small user-override `n` (which exists
# on main and fills in seconds) the window is filled and a step is forced with the harness command `compact_now`, which writes the notes the step needs and
# starts it; a fact said only in a moved-out exchange (the first one: its note is the oldest and its fact line the oldest fact) is asked about three ways:
#   (i)   recall on: the reply uses the fact and the prompt holds it once, in the memory block (its note and its fact line count as that one block), in no
#         recall block and in no raw turn, counted per block in the rendered prompt;
#   (ii)  recall off, the tool on, the memory block cut: the model calls `search_memory` in its own native format and the reply uses the fact;
#   (iii) the memory block cut so that the note is dropped by the 4.2 order (oldest notes, then oldest facts): `n` is set from `memory_state` to
#         `sys + rul + tools + T + (mem - every note - the fact line holding the fact) + the newest exchange + R`, rounded down to a multiple of 256 (the
#         context granularity; the second load), read back from the loaded model, and `memory_state` (`preview`) must show neither the note nor the fact
#         line before the question is asked; recall on: the fact comes from the raw turn, once, in the recall block.
# Usage: validation/c04-lookup.sh <model key>
# covers: Volocal/LLM/ContextAssembler.swift Volocal/LLM/LocalLlamaProvider+Memory.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/PromptFitter.swift Volocal/LLM/NoteWriters.swift Volocal/LLM/LlamaContext+Notes.swift
# covers: Volocal/LLM/CompactionJob.swift Volocal/Memory/MemoryBlock.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineMemory.swift Volocal/Memory/RecallBlock.swift Volocal/Tools/MemoryTool.swift
# covers: Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Debug/HarnessCommandsCompact.swift scripts/c01-model.py scripts/c01-lib.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C04/<key>-lookup-*.json. Every setting the run changes is put back on every path out.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C04"; mkdir -p "$EV"
D=scripts/device.sh
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
RAW="${1:-}"
c01_resolve "${RAW%%+*}"
KEY="$RAW-lookup"
NCTX="${C04_LOOKUP_N:-4096}"            # the user-override size (the one C01 measured its override baseline at)
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${C04_TURN_LIMIT_S:-120}"
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$KEY-$n.json" 2>&1; }
j() { python3 -I - "$EV/$KEY-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":$TURN_LIMIT}" $((TURN_LIMIT+20)); }
loaded_n() { c "$1" bg_state; j "$1" 'r["nCtx"]'; }

# The build (and its bundled C01 calibration) is installed by c01@0-install; this check fails unless the phone still runs it.
. scripts/c01-install-check.sh
c01_require_install calibration
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
c settings0 get_settings; c cfg0 llm_config '{}'; c saving0 timeline_saving '{}'
PARSED="$(python3 -I - "$EV/$KEY-settings0.json" "$EV/$KEY-saving0.json" "$EV/$KEY-cfg0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,cf,f=s(sys.argv[1]),s(sys.argv[2]),s(sys.argv[3]),sys.argv[4]
print("MODE0=%s SAVING0=%s CAM0=%s RECALL0=%s CTX0='%s' TOK0=%s AUTO0=%s GREEDY0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"],
      "true" if st["memory"]["autoRecall"] else "false", json.dumps(st.get("ctxByModelID",{}).get(f)), cf["maxTokens"], "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true", "true" if cf["temperature"]==0 else "false"))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd llm_config "{\"maxTokens\":$TOK0}" >/dev/null 2>&1
    [ "$GREEDY0" = true ] || $D cmd llm_config '{"greedy":false}' >/dev/null 2>&1   # sampling back as the first llm_config read it
    $D cmd timeline_saving "{\"on\":$SAVING0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":$AUTO0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":$CTX0}" >/dev/null 2>&1
    $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-restore-select.json" 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1

# 1. The small override size, local only, recall on, a short reply.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
$D cmd timeline_saving '{"on":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":true}" >/dev/null
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$NCTX}}" >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":96,"greedy":true}'   # greedy, as t03 reads replies
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
echo "== $BASEKEY lookup at override n=$NCTX"
LN="$(loaded_n bg0)"
ck "$EV/$KEY-bg0.json" 'r["nCtx"]==int("'"$NCTX"'")' "the model loaded at the override size ($LN)"

# 2. The fact is said in the first exchange; its note is written; the window is filled and a step is forced.
# The planted exchange and the questions share a name the term rule of the gate accepts (4.10: a query term the row's text matches that the embedding model's tokenizer splits
# into several pieces; 'Quillfeather' is qui ##ll ##fe ##ath ##er in bge-small-en-v1.5's vocabulary, 'locker' and 'number' are one piece each): T03 plants its facts the same way.
turn p1 "My locker number at the Quillfeather gym is 4417, please remember it."
c ts0 timeline_state; LAST="$(j ts0 'r["nextSeq"]-1')"
for _ in $(seq 1 30); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms0 memory_state
  python3 -I - "$EV/$KEY-ms0.json" "$LAST" <<'PY' && break
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-1 and r["facts"]>=1 else 1)
PY
done
# What the cut must leave room for, measured by the app: the planted rows as a tool result, with the window empty and no block shown (so nothing excludes them).
$D cmd reset_chat >/dev/null
c tool0 memory_tool_run '{"query":"locker","limit":5}'
ck "$EV/$KEY-ms0.json" 'r["notes"]>=1 and r["facts"]>=1' "the note and the fact line of the first exchange were written ($(j ms0 'r["notes"]') notes, $(j ms0 'r["facts"]') facts)"
# A long fact line, written right after the planted one (so it is the second oldest): when the block is cut by the 4.2 order the planted line and this one go
# together and the room they held is left over, which is the room the recall block (iii) and the tool result (ii) need.
python3 -I - > "$EV/$KEY-big.json" <<'PY'
import json
words=" ".join("filler%d"%i for i in range(220))
print(json.dumps({"turns":[{"role":"user","text":"A line for the long fact."},{"role":"assistant","text":"Noted."}],"facts":[{"text":"Filler line "+words,"turn":0}],"reset":False}))
PY
$D cmd timeline_seed "$(cat "$EV/$KEY-big.json")" 120 > "$EV/$KEY-bigres.json" 2>&1
c bud0 budget_state
EXCH="$(python3 -I - "$EV/$KEY-bud0.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
print(max(2,int(r["H"])//(4*60)))   # half the window: the note job and the build need free cells beside the live prompt
PY
)"
# The earlier exchanges are natural lines (scripts/fixtures/recall-seed.py, without the one that holds a number like the planted one), not generated
# passages: the notes and fact lines of "history user N" passages ("I'm history user 5") made the model answer as that user and crowded the recall gate.
SEEDARGS="$(python3 -I - <<'PY'
import json,re,sys
src=open("scripts/fixtures/recall-seed.py").read()
ns={}
exec(src[src.index("PAIRS = ["):src.index("# The questions of the turns in t03.sh")],ns)
pairs=[list(p) for p in ns["PAIRS"] if "4471" not in p[0]]
print(json.dumps({"pairs":pairs}))
PY
)"
c seed bg_seed "$SEEDARGS"
ck "$EV/$KEY-seed.json" 'r.get("exchanges",0)>=2' "the history was seeded with natural exchanges ($(j seed 'r.get("exchanges",0)') exchanges; a build older than bg_seed pairs seeds none)"
c bgs bg_state; c sts step_state
c cn compact_now '{"wait":420}' 460
c bge bg_state
c cns memory_state
ck "$EV/$KEY-cn.json" 'r.get("coveredThrough",-1)>=r.get("needed",1<<60)' "the step was started with every note it needs written ($(j cn 'r.get("how", r.get("error"))'); writers unavailable: $(j cns 'r["noteJob"]["unavailable"]'); passes ended: $(j cns 'r["noteJob"]["exits"]'))"

# 3. (i) Recall on, the memory block shows the note and the fact line.
turn i1 "What is my locker number at the Quillfeather gym?"
c msi memory_state '{"find":"4417"}'
ck "$EV/$KEY-i1.json" '"4417" in r["reply"]' "(i) recall on: the reply uses the fact"
ck "$EV/$KEY-msi.json" 'r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0 and r["find"]["rawTurns"]==0' "(i) the fact is in the prompt once, in the memory block (note and fact line as one block), in no recall block and no raw turn"

# 4. (iii) The window is set so that the block drops the note and the fact line (the second load), read back and checked before a question is asked.
c msc memory_state
TARGET="$(python3 -I - "$EV/$KEY-msc.json" "$EV/$KEY-tool0.json" <<'PY'
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
r,tool=ld(sys.argv[1]),ld(sys.argv[2])
b=r["budget"]; blk=r["local"]
facts=blk["facts"]
bigi=next(i for i,f in enumerate(facts) if f["text"].startswith("Filler line"))
after=sum(f["tokens"] for f in facts[bigi+1:])                      # the fact lines newer than the long one stay in the block
head=r["mem"]-sum(e["tokens"] for e in blk["entries"])-sum(f["tokens"] for f in facts)   # what the block spends beside its lines (its headers)
need=2*tool["tokens"]                                               # the planted rows twice, as a recall block and as a tool result (measured by the app)
gran=256                                                            # the context pads to this: rounding down takes at most gran-1 of the room, so it is added
assert need+gran<facts[bigi]["tokens"], "the long line must be larger than the room left, or it would not be the line the cut ends on"
t=b["sys"]+b["rul"]+b["tools"]+b["T"]+after+head+need+gran+r["newestExchange"]+b["R"]
print((t//gran)*gran)
PY
)"
echo "   n for the cut block: $TARGET (from memory_state)"
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$TARGET}}" >/dev/null
c sel2 select_model "{\"id\":\"$FILE\",\"force\":true}" 300
LN2="$(loaded_n bg1)"
ck "$EV/$KEY-bg1.json" 'r["nCtx"]>0' "the model reloaded at n=$LN2 (asked $TARGET, the context pads to a multiple of 256)"
c pre memory_state '{"preview":true,"find":"4417"}'
ck "$EV/$KEY-pre.json" '"4417" not in json.dumps(r["preview"].get("entries",[])) and "4417" not in json.dumps(r["preview"].get("facts",[]))' "before the question: the block the next prompt would carry holds neither the note nor the fact line"
# What the recall gate sees for this question in this state (the rows it searched, its cut and gap, the best rows), before the question is asked.
c rp recall_probe '{"text":"What is my locker number at the Quillfeather gym?","survey":5}'
ck "$EV/$KEY-rp.json" 'r["passed"]>=1 and len(r["termRows"])>=1' "(iii) the recall gate passes the planted rows for this question (rows searched $(j rp 'r["rowsSearched"]'), passed $(j rp 'r["passed"]'), term rows $(j rp 'r["termRows"]'), gap $(j rp 'r.get("gap")') against the cut $(j rp 'r["cut"]'))"
turn iii1 "What is my locker number at the Quillfeather gym?"
c msiii memory_state '{"find":"4417"}'
ck "$EV/$KEY-iii1.json" '"4417" in r["reply"]' "(iii) the block cut: recall on, the reply uses the fact from the raw turn"
ck "$EV/$KEY-msiii.json" 'r["find"]["memoryBlock"]==0 and r["find"]["recallBlocks"]>=1' "(iii) the fact appears in the recall block and not in the memory block"

# 5. (ii) Recall off, the tool on, the block still cut: the model calls search_memory in its own format and uses the fact.
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
# The (iii) reply sits in the window right before this question; if it says the number is unknown the model answers the same way without calling the tool.
# The window starts empty, so the tool is the only way to the fact.
$D cmd reset_chat >/dev/null
# The question is one of the memory tool's own phrasings (VolocalTests/Resources/memory-phrases.json: "Can you recall what I said about ..."): in this state the opener
# probability of the call is 0.2286 against the threshold 0.1658 (NativeToolCalling.memoryOnlyThreshold, plan 4.11), where "Which number did I give you ... Look it up in your memory." gives 0.0946.
# The phrasing names the gym: the model's query then holds the name, which is what the gate's term rule accepts for a call without a limit (4.10, 4.11); asked about "my locker"
# it searched for "locker" alone and the gated path answered nothing found. Opener probability 0.5011 (threshold 0.1658) in the recorded state, query "Quillfeather gym".
turn ii1 "Can you recall what I said about the Quillfeather gym?"
c lpii last_prompt
c rowsii timeline_rows '{"last":8}'
ck "$EV/$KEY-rowsii.json" 'any(x["role"]=="tool" and x.get("tool")=="search_memory" for x in r["rows"][max(i for i,y in enumerate(r["rows"]) if y["role"]=="user" and y["text"].startswith("Can you recall")):])' "(ii) the model called search_memory (a tool row of the exchange)"
ck "$EV/$KEY-ii1.json" '"4417" in r["reply"]' "(ii) the reply uses the fact the tool returned"
exit $fail
