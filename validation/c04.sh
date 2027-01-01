#!/usr/bin/env bash
# per-model: python3 scripts/c01-model.py --list
# C04 (context plan 4.2, 4.3, 4.4, 4.6) on the iPhone, one model per invocation: auto-compaction on the local path at the model's loaded size.
#   a name, a number and a preference are planted in the first exchanges; the note job writes their notes in the breaks (the writer, `c`, the job time and the
#     rejections are recorded); the history is then seeded and live turns follow until the planted exchanges are only in the memory block;
#   asked again with Auto-compact on the reply uses the fact and the prompt carries it once, in the memory block (recall is off, so nothing else can supply it);
#     with Auto-compact off the reply does not (the prompt has no memory block), and switching it on again brings the answer back;
#   the mood tag is produced on every reply; no prompt is above `n`;
#   turns injected right after each reply (short breaks): the notes still complete across the breaks; turns injected back to back: the conversation stays
#     inside the window; first token and first audio per spoken turn reached, the turn that interrupts a note job included;
#   after a relaunch the notes and facts are in the first prompt and the planted items are still recalled; the raw turn count is never reduced by a step,
#     and the notes written are never fewer than before.
# The note size `c` is max(learned, shipped calibration) (CompactionJob), so for a model whose `noteChunkTokens` is shipped it is that value from the first note and the long exchanges cannot raise it; the check asserts that, and the raise only where none is shipped (the measurement path).
# Usage: validation/c04.sh <model key>   (scripts/c01-model.py --list)
# covers: Volocal/LLM/CompactionJob.swift Volocal/LLM/ContextAssembler.swift Volocal/LLM/NoteWriters.swift Volocal/LLM/LlamaContext+Notes.swift Volocal/LLM/LocalLlamaProvider+Memory.swift
# covers: Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/BackgroundWork.swift Volocal/LLM/PromptFitter.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/ContextBudget.swift
# covers: Volocal/Memory/MemoryBlock.swift Volocal/Memory/MemoryContext.swift Volocal/Memory/MemoryTypes.swift Volocal/Memory/TimelineMemory.swift Volocal/Memory/TimelineSearch.swift
# covers: Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Persona/PromptComposer.swift Volocal/App/SettingsStore.swift
# covers: Volocal/Debug/HarnessCommandsCompact.swift Volocal/Debug/HarnessCommandsBackground.swift Volocal/Resources/context-calibration.json scripts/c01-model.py scripts/c01-lib.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C04/<key>-*.json. Every setting the run changes is put back on every path out.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C04"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
RAW="${1:-}"
c01_resolve "${RAW%%+*}"
KEY="$RAW"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${C04_TURN_LIMIT_S:-120}"
NOTES_LIMIT="${C04_NOTES_LIMIT_S:-180}"   # the longest the run waits for the notes of the planted exchanges
FILL_S="${C04_FILL_S:-100}"               # the seeded history is what the model reads in this many seconds at its measured reading speed
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$KEY-$n.json" 2>&1; }
j() { python3 -I - "$EV/$KEY-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() {
  c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":$TURN_LIMIT}" $((TURN_LIMIT+20))
  # A turn that got no reply: the app log of the turn is saved now, before anything relaunches the app (the log reads the current process only).
  if [ "$(j "$1" 'r.get("ok", True)' 2>/dev/null)" = false ] || ! grep -q '"prefix"' "$EV/$KEY-$1.json" 2>/dev/null; then
    $D logs "c04-$1" $((TURN_LIMIT+30)) > /dev/null 2>&1 || true
  fi
}
# 0. The phone runs this lane's build, the model is on it, and the settings to put back are read.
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
print("MODE0=%s SAVING0=%s CAM0=%s RECALL0=%s TOK0=%s AUTO0=%s GREEDY0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"],
      "true" if st["memory"]["autoRecall"] else "false", cf["maxTokens"], "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true", "true" if cf["temperature"]==0 else "false"))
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
    $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-restore-select.json" 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1

# 1. The model at its loaded (automatic) size, local only, no camera, recall off so only the memory block can supply an old fact, a short reply.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
$D cmd timeline_saving '{"on":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":true}" >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":96,"greedy":true}'   # replies are read for a fact: greedy, as t03 and the lookups do (it ran at temperature 0.7)
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
c s0 bg_state; c bud0 budget_state
N="$(j bud0 'r["n"]')"
echo "== $BASEKEY at its loaded size n=$N"
ck "$EV/$KEY-bud0.json" 'r["n"]>0 and r["mem"]==0' "the model loaded at its automatic size ($N) with no memory block yet"

# 2. The planted exchanges: a name, a number and a preference, as real turns.
turn p1 "My name is Dana and I live in Lisbon."
turn p2 "My locker number is 4417, please remember it."
turn p3 "My favourite colour is green."
for t in p1 p2 p3; do ck "$EV/$KEY-$t.json" 'len(r["reply"])>0' "planted exchange $t answered"; done
c rows timeline_rows '{"last":6}'
ck "$EV/$KEY-rows.json" 'all(x.get("raw","").lstrip().startswith("[mood:") for x in r["rows"] if x["role"]=="assistant")' "the mood tag is produced on every reply (raw reply rows)"
# The notes of the planted exchanges are written in the breaks (the writer is this model).
c ts0 timeline_state
LAST="$(j ts0 'r["nextSeq"]-1')"
NOTED=0
for _ in $(seq 1 $((NOTES_LIMIT/10))); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms0 memory_state
  if python3 -I - "$EV/$KEY-ms0.json" "$LAST" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-2 else 1)
PY
  then NOTED=1; break; fi
done
ck "$EV/$KEY-ms0.json" '"'"$NOTED"'"=="1" and r["notes"]>=1 and r["facts"]>=1' "the notes of the planted exchanges were written in the breaks ($(j ms0 'r["notes"]') notes, $(j ms0 'r["facts"]') fact lines)"
ck "$EV/$KEY-ms0.json" 'r["noteJob"]["accepted"]>=1' "the job accepted notes; rejections: $(j ms0 'r["noteJob"]["rejections"]'), failures $(j ms0 'r["noteJob"]["failures"]')"
# `c` (plan 4.3) is the largest source a note of this model has passed with, and it grows only when a larger source is tried: three planted exchanges
# of a few words leave it at their size, so three long exchanges of everyday talk (about 90, 180 and 290 tokens) are spoken and noted before it is recorded.
L1="This morning I took the long way to work along the river because the fog was lifting and the light on the water was lovely, then I stopped at the small bakery on the corner for a coffee and one of those almond pastries, chatted with the owner about her new oven, and still made it to my desk ten minutes early, which almost never happens on a Monday."
L2="Over the weekend we finally cleared out the garage, which took most of Saturday and half of Sunday. We found my old bicycle under a pile of camping gear, two boxes of books I thought I had given away years ago, a tent with a broken pole, and a crate of my grandmother's jam jars. We kept the bicycle and the books, took the tent to the recycling centre, and I spent Sunday evening washing the jars because I want to try making plum jam this autumn. My neighbour came over to borrow the ladder and ended up staying for dinner, so we made a big pot of pasta and talked about the allotment plans for next spring, where he wants to try growing garlic and I want to try beans again after last year's disappointment."
L3="I want to tell you about the trip we took last month, because I keep thinking about it. We drove up the coast for five days, stopping in small towns rather than the famous places. The first night we stayed in a guesthouse run by a retired teacher who made bread every morning and told us where the locals swim. The second day it rained all afternoon, so we sat in a tiny museum about the fishing fleet and read every single label, which sounds dull but was wonderful. On the third day we walked eleven miles along the cliff path, saw seals on the rocks below, and ate sandwiches in the wind with our backs against a stone wall. The fourth day was the best: a little harbour town where a brass band was playing on the quay for no reason anyone could explain, and we ate fish and chips on the sea wall while children jumped off the pier into water that must have been freezing. On the last day we drove home slowly, stopped twice for tea, and agreed that we should travel like this more often, with no plan beyond the next town and no need to see anything in particular. I already want to go back and do the same route in winter to see how different it feels."
turn l1 "$L1"; turn l2 "$L2"; turn l3 "$L3"
for t in l1 l2 l3; do ck "$EV/$KEY-$t.json" 'len(r["reply"])>0' "long exchange $t answered"; done
c ts0b timeline_state
LASTB="$(j ts0b 'r["nextSeq"]-1')"
NOTEDB=0
for _ in $(seq 1 $((NOTES_LIMIT/10))); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms0b memory_state
  if python3 -I - "$EV/$KEY-ms0b.json" "$LASTB" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-2 else 1)
PY
  then NOTEDB=1; break; fi
done
NOTES0="$(j ms0 'r["notes"]')"; C0="$(j ms0 'int((r["noteJob"]["c"] or {}).get("'"$FILE"'") or 0)')"
ck "$EV/$KEY-ms0b.json" '"'"$NOTEDB"'"=="1" and r["notes"]>int("'"$NOTES0"'")' "the notes of the long exchanges were written too ($(j ms0b 'r["notes"]') notes, $NOTES0 before them)"
python3 -I - "$EV/$KEY-ms0b.json" "$EV/$KEY-c.json" "$FILE" "$C0" "$BASEKEY" "$LAST" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
jobs=r["noteJob"]["jobs"]; ok=[x for x in jobs if x.get("accepted")]
# `c` of the LOCAL model's notes (the writer the calibration entry is read for): the remote writer's own `c` is another model's and is not shipped.
c=int((r["noteJob"]["c"] or {}).get(sys.argv[3]) or 0); c0=int(sys.argv[4])
json.dump({"noteChunkTokens":c,"jobs":jobs,"c":r["noteJob"]["c"],"seconds":sum(x["seconds"] for x in jobs)},open(sys.argv[2],"w"),indent=1)
print("RECORD c =",c,"tokens of source (largest accepted source %d, %d after the planted exchanges alone); job time %.1f s over %d jobs; rejections %s"%(max([x["sourceTokens"] for x in ok] or [0]),c0,sum(x["seconds"] for x in jobs),len(jobs),r["noteJob"]["rejections"]))
shipped=int((json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[5],{}) or {}).get("noteChunkTokens") or 0)
if shipped:
    long=[x["sourceTokens"] for x in ok if x["first"]>int(sys.argv[6])]
    ok2=c0==shipped and c==shipped and bool(long) and max(long)<=c and max(long)==c
    print(("PASS " if ok2 else "FAIL ")+"the shipped calibration (%d) is c after the planted exchanges (%d) and after the long exchanges (%d), and their note jobs were cut at c (largest source %d)"%(shipped,c0,c,max(long or [0])))
else:
    ok2=c>c0
    print(("PASS " if ok2 else "FAIL ")+"the long exchanges raised the model's note size c above the planted exchanges' (%d > %d)"%(c,c0))
sys.exit(0 if ok2 else 1)
PY
echo "  (to ship it: scripts/c01-calibration.py chunk $BASEKEY $EV/$KEY-c.json)"

# 3. History seeded so the planted exchanges are only in the memory block; live turns follow.
V="$(python3 -I - "$BASEKEY" <<'PY'
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
print(int((m.get("baseline") or {}).get("readTokensPerSecond") or 100))
PY
)"
EXCH="$(python3 -I - "$V" "$FILL_S" "$EV/$KEY-bud0.json" <<'PY'
import json,sys
v,fill=float(sys.argv[1]),float(sys.argv[2])
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[3])))
print(max(2,min(int(v*fill)//(2*60), int(r["H"])//(2*60))))
PY
)"
# The seeded exchanges come with their notes (the harness writes one note each, as t05-seed does), so the window is filled to what the step needs and the note job owes the
# check only its own turns (q1..q4 and b1..b3: seven notes) instead of one note for each of the ~83 exchanges nobody said.
c seed bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60,\"notes\":true}"
turn q1 "What is my name and where do I live?"
c ms1 memory_state '{"find":"Dana"}'
c lp1 last_prompt
ck "$EV/$KEY-q1.json" '"dana" in r["reply"].lower()' "asked again with Auto-compact on, the reply uses the name"
ck "$EV/$KEY-ms1.json" 'r["local"]["shown"] and r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0 and r["find"]["rawTurns"]==0' "the fact is in the prompt once, in the memory block, and in no recall block and no raw turn"
ck "$EV/$KEY-q1.json" 'r["prefix"]["total"]<=int("'"$N"'")' "the prompt ($(j q1 'r["prefix"]["total"]') tokens) is not above n=$N"
turn q2 "What is my locker number?"
ck "$EV/$KEY-q2.json" '"4417" in r["reply"]' "the number comes back too"
c rows2 timeline_rows '{"last":4}'
ck "$EV/$KEY-rows2.json" 'all(x.get("raw","").lstrip().startswith("[mood:") for x in r["rows"] if x["role"]=="assistant")' "the mood tag is produced on every reply after compaction"

# 4. Auto-compact off: the prompt has no memory block and the reply does not know; on again: it does.
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":false}" >/dev/null
turn q3 "What is my favourite colour?"
c ms3 memory_state '{"find":"green"}'
ck "$EV/$KEY-q3.json" '"green" not in r["reply"].lower()' "with Auto-compact off the reply does not know the colour"
ck "$EV/$KEY-ms3.json" 'not r["local"]["shown"] and r["find"]["memoryBlock"]==0 and r["mem"]==0' "with Auto-compact off the prompt carries no memory block (mem 0)"
c st3 timeline_state; TURNS3="$(j st3 'r["turns"]')"
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":true}" >/dev/null
turn q4 "What is my favourite colour, please?"
ck "$EV/$KEY-q4.json" '"green" in r["reply"].lower()' "with Auto-compact on again the reply uses the colour"
c ms4 memory_state '{"find":"green"}'
ck "$EV/$KEY-ms4.json" 'r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0' "and the colour is in the memory block"

# 5. Turns injected right after each reply (short breaks): the notes complete across the breaks; then back to back.
for i in 1 2 3; do turn b$i "Tell me one small thing about the number $((i+10)), in one short sentence."; done
c ms5 memory_state
LAST5="$(python3 -I - "$EV/$KEY-ms5.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
print(r["coveredThrough"])
PY
)"
# The note job's own state decides, not a clock: the run goes on while the job is running or has work pending; once it is idle the notes are
# complete or the line fails at once.
DONE=0; IDLE=false
while [ "$IDLE" != true ]; do
  c w6 bg_wait '{"for":"idle","timeout":10}' 30; IDLE="$(j w6 'r["reached"]' 2>/dev/null)"
  [ "$IDLE" = true ] || [ "$IDLE" = false ] || { echo "FAIL the idle work's state could not be read: $(head -c 300 "$EV/$KEY-w6.json")"; fail=1; break; }
done
c ms6 memory_state; c ts6 timeline_state
if python3 -I - "$EV/$KEY-ms6.json" "$EV/$KEY-ts6.json" <<'PY'
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
m,t=ld(sys.argv[1]),ld(sys.argv[2])
sys.exit(0 if m["coveredThrough"]>=t["nextSeq"]-3 else 1)
PY
then DONE=1; fi
ck "$EV/$KEY-ms6.json" '"'"$DONE"'"=="1"' "after turns with short breaks the notes still complete across the breaks (covered through row $(j ms6 'r["coveredThrough"]'))"
for i in 1 2 3 4 5; do turn k$i "One more small thing about the number $((i+20)), in one short sentence."; done
python3 -I - "$EV" "$KEY" "$N" <<'PY' || fail=1
import json,sys
ev,key,n=sys.argv[1:4]
ld=lambda f:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{f}.json")))
names=[f"k{i}" for i in range(1,6)]+[f"b{i}" for i in (1,2,3)]
ts={f:ld(f) for f in names}
lost=[f for f in names if "prefix" not in ts[f]]   # an injected turn that got no reply: the harness file holds its error, not a reply
for f in lost:
    err=json.load(open(f"{ev}/{key}-{f}.json")).get("error")
    print(f"FAIL turn {f} produced no reply ({err}); the app log of the turn: build/evidence/c04-{f}.log")
ok=not lost and all(t["prefix"]["total"]<=int(n) for t in ts.values())
if not lost: print(("PASS " if ok else "FAIL ")+"turns back to back and after short breaks: every prompt stays inside n=%s (largest %d)"%(n,max(t["prefix"]["total"] for t in ts.values())))
sys.exit(0 if ok else 1)
PY

# 6. Spoken turns: first token and first audio reached, and a turn that interrupts a note job.
Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence." "What about the number four, in one short sentence?" "And the number five, in one short sentence.")
for i in 0 1 2 3 4; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c04-q$i.aiff)" --destination Documents/c04-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done
c sp0 bg_turn '{"audio":"c04-q0.aiff"}' 80
for i in 1 2 3; do c sp$i bg_turn "{\"audio\":\"c04-q$i.aiff\"}" 80; $D cmd bg_wait '{"for":"idle","timeout":120}' 140 >/dev/null 2>&1; done
# The turn that interrupts a note job: it follows the last reply at once, while the break is still being used.
c sp4 bg_turn '{"audio":"c04-q4.aiff"}' 80
python3 -I - "$EV" "$KEY" "$BASEKEY" <<'PY' || fail=1
import json,sys
ev,key,base=sys.argv[1:4]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
turns=[ld(f"sp{i}") for i in (1,2,3)]; extra=ld("sp4")
cal=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(base,{})
b=cal.get("baseline")
def p50(v): v=sorted(v); return v[len(v)//2]
ok=True
def gate(name,c,detail=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+name+(" "+detail if detail else ""))
gate("spoken turns reached first audio",all(t["firstAudioMs"]>0 and t["firstTokenMs"]>0 for t in turns),"; ".join("%.0f/%.0f ms"%(t["firstTokenMs"],t["firstAudioMs"]) for t in turns))
gate("no audio underruns on the turns (AU03)",all(t["underruns"]==0 for t in turns+[extra]),"%s"%[t["underruns"] for t in turns+[extra]])
gate("every spoken turn starts within the fixed limit of AU03 (first audio within 4000 ms)",all(t["firstAudioMs"]<=4000 for t in turns+[extra]),"%s ms"%[round(t["firstAudioMs"]) for t in turns+[extra]])
normal=p50([t["firstTokenMs"] for t in turns])
print("REPORT the turn that followed at once (a note job may have been running): first token %.0f ms (%.0f ms over a normal turn), job stops %s, measured stop latency of a chunk %s ms"%(extra["firstTokenMs"],extra["firstTokenMs"]-normal,extra["stops"],(b or {}).get("stopLatencyMs")))
sys.exit(0 if ok else 1)
PY

# 7. A relaunch: the notes and facts are in the first prompt and the planted items are still recalled. Raw turns are never fewer.
c st7 timeline_state; c ms7 memory_state
TURNS7="$(j st7 'r["turns"]')"; NOTES7="$(j ms7 'r["notes"]')"; FACTS7="$(j ms7 'r["facts"]')"
ck "$EV/$KEY-st7.json" 'r["turns"]>=int("'"$TURNS3"'")' "the saved turns were never reduced by a step ($TURNS3 then, $TURNS7 now)"
$D terminate >/dev/null 2>&1; $D launch >/dev/null 2>&1
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c sel2 select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c ms8 memory_state
ck "$EV/$KEY-ms8.json" 'r["notes"]>=int("'"$NOTES7"'") and r["facts"]>=int("'"$FACTS7"'")' "after a relaunch the notes ($(j ms8 'r["notes"]')) and facts ($(j ms8 'r["facts"]')) are all still there"
turn r1 "What is my name?"
c ms9 memory_state '{"find":"Dana"}'
ck "$EV/$KEY-r1.json" '"dana" in r["reply"].lower()' "after the relaunch the planted name is still recalled"
ck "$EV/$KEY-ms9.json" 'r["find"]["memoryBlock"]>=1' "and it is in the first prompt's memory block ($(j ms9 'r["local"]["tokens"]') tokens)"
c st9 timeline_state
ck "$EV/$KEY-st9.json" 'r["turns"]>=int("'"$TURNS7"'")' "the raw turn count is unchanged by the steps and the relaunch"
exit $fail
