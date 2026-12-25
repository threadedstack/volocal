#!/usr/bin/env bash
# C04 (context plan 4.2, 4.3, 4.4, 4.6) on the iPhone, one model per invocation: auto-compaction on the local path at the model's loaded size.
#   a name, a number and a preference are planted in the first exchanges; the note job writes their notes in the breaks (the writer, `c`, the job time and the
#     rejections are recorded); the history is then seeded and live turns follow until the planted exchanges are only in the memory block;
#   asked again with Auto-compact on the reply uses the fact and the prompt carries it once, in the memory block (recall is off, so nothing else can supply it);
#     with Auto-compact off the reply does not (the prompt has no memory block), and switching it on again brings the answer back;
#   the mood tag is produced on every reply; no prompt is above `n`;
#   turns injected right after each reply (short breaks): the notes still complete across the breaks; turns injected back to back: the conversation stays
#     inside the window; first token and first audio per spoken turn against the C01 baseline (4.6), the turn that interrupts a note job included;
#   after a relaunch the notes and facts are in the first prompt and the planted items are still recalled; the raw turn count is never reduced by a step,
#     and the notes written are never fewer than before.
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
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":$TURN_LIMIT}" $((TURN_LIMIT+20)); }
# Waits (inside the phone) until the notes cover every complete exchange, or the limit passes.
notes_done() {   # <tag>
  local t0=$SECONDS
  while [ $((SECONDS-t0)) -lt "$NOTES_LIMIT" ]; do
    $D cmd bg_wait '{"for":"idle","timeout":20}' 40 > /dev/null 2>&1
    c "$1" memory_state
    python3 -I - "$EV/$KEY-$1.json" "$EV/$KEY-ts.json" <<'PY' && return 0
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
m=ld(sys.argv[1]); open(sys.argv[2],"w").write(json.dumps(m))
# Every complete exchange is noted: the last note ends at the row before the newest exchange's user row.
sys.exit(0 if m["noteJob"]["accepted"]>0 and m["coveredThrough"]>=m.get("lastCompleteRow",0) else 1)
PY
  done
  return 1
}

# 0. The phone runs this lane's build, the model is on it, and the settings to put back are read.
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
$D ensure >/dev/null 2>&1
read -r WANT WANTFP < "$ROOT/build/c01-installed.identity" 2>/dev/null || WANT=""
[ -n "$WANT" ] && [ "$(phone_identity)" = "$WANT" ] && [ "$(scripts/review.sh fingerprint)" = "$WANTFP" ] || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
c settings0 get_settings; c cfg0 llm_config '{}'; c saving0 timeline_saving '{}'
PARSED="$(python3 -I - "$EV/$KEY-settings0.json" "$EV/$KEY-saving0.json" "$EV/$KEY-cfg0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,cf,f=s(sys.argv[1]),s(sys.argv[2]),s(sys.argv[3]),sys.argv[4]
print("MODE0=%s SAVING0=%s CAM0=%s RECALL0=%s TOK0=%s AUTO0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"],
      "true" if st["memory"]["autoRecall"] else "false", cf["maxTokens"], "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd llm_config "{\"maxTokens\":$TOK0}" >/dev/null 2>&1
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
c llm llm_config '{"maxTokens":96}'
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
ck "$EV/$KEY-rows.json" 'all(x["raw"].lstrip().startswith("[mood:") for x in r["rows"] if x["role"]=="assistant")' "the mood tag is produced on every reply (raw reply rows)"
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
python3 -I - "$EV/$KEY-ms0.json" "$EV/$KEY-c.json" "$FILE" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
jobs=r["noteJob"]["jobs"]; ok=[x for x in jobs if x.get("accepted")]
c=max([x["sourceTokens"] for x in ok] or [0])
json.dump({"noteChunkTokens":c,"jobs":jobs,"c":r["noteJob"]["c"],"seconds":sum(x["seconds"] for x in jobs)},open(sys.argv[2],"w"),indent=1)
print("RECORD c =",c,"tokens of source; job time %.1f s over %d jobs; rejections %s"%(sum(x["seconds"] for x in jobs),len(jobs),r["noteJob"]["rejections"]))
PY
echo "  (to ship it: scripts/c01-calibration.py chunk $BASEKEY $EV/$KEY-c.json)"

# 3. History seeded so the planted exchanges are only in the memory block; live turns follow.
c cal calibration_baseline 2>/dev/null || true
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
c seed bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60}"
turn q1 "What is my name and where do I live?"
c ms1 memory_state '{"find":"Dana"}'
c lp1 last_prompt
ck "$EV/$KEY-q1.json" '"dana" in r["reply"].lower()' "asked again with Auto-compact on, the reply uses the name"
ck "$EV/$KEY-ms1.json" 'r["local"]["shown"] and r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0 and r["find"]["rawTurns"]==0' "the fact is in the prompt once, in the memory block, and in no recall block and no raw turn"
ck "$EV/$KEY-q1.json" 'r["prefix"]["total"]<=int("'"$N"'")' "the prompt ($(j q1 'r["prefix"]["total"]') tokens) is not above n=$N"
turn q2 "What is my locker number?"
ck "$EV/$KEY-q2.json" '"4417" in r["reply"]' "the number comes back too"
c rows2 timeline_rows '{"last":4}'
ck "$EV/$KEY-rows2.json" 'all(x["raw"].lstrip().startswith("[mood:") for x in r["rows"] if x["role"]=="assistant")' "the mood tag is produced on every reply after compaction"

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
t0=$SECONDS; DONE=0
while [ $((SECONDS-t0)) -lt "$NOTES_LIMIT" ]; do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms6 memory_state; c ts6 timeline_state
  if python3 -I - "$EV/$KEY-ms6.json" "$EV/$KEY-ts6.json" <<'PY'
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
m,t=ld(sys.argv[1]),ld(sys.argv[2])
sys.exit(0 if m["coveredThrough"]>=t["nextSeq"]-3 else 1)
PY
  then DONE=1; break; fi
done
ck "$EV/$KEY-ms6.json" '"'"$DONE"'"=="1"' "after turns with short breaks the notes still complete across the breaks (covered through row $(j ms6 'r["coveredThrough"]'))"
for i in 1 2 3 4 5; do turn k$i "One more small thing about the number $((i+20)), in one short sentence."; done
python3 -I - "$EV" "$KEY" "$N" <<'PY' || fail=1
import json,sys
ev,key,n=sys.argv[1:4]
ld=lambda f:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{f}.json")))
ts=[ld(f"k{i}") for i in range(1,6)]+[ld(f"b{i}") for i in (1,2,3)]
ok=all(t["prefix"]["total"]<=int(n) for t in ts)
print(("PASS " if ok else "FAIL ")+"turns back to back and after short breaks: every prompt stays inside n=%s (largest %d)"%(n,max(t["prefix"]["total"] for t in ts)))
sys.exit(0 if ok else 1)
PY

# 6. Spoken turns: first token and first audio against the C01 baseline (4.6), and a turn that interrupts a note job.
Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence." "What about the number four, in one short sentence?" "And the number five, in one short sentence.")
for i in 0 1 2 3 4; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c04-q$i.aiff)" --destination Documents/c04-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done
c sp0 bg_turn '{"audio":"c04-q0.aiff","limitS":120}' 140
for i in 1 2 3; do c sp$i bg_turn "{\"audio\":\"c04-q$i.aiff\",\"limitS\":120}" 140; $D cmd bg_wait '{"for":"idle","timeout":120}' 140 >/dev/null 2>&1; done
# The turn that interrupts a note job: it follows the last reply at once, while the break is still being used.
c sp4 bg_turn '{"audio":"c04-q4.aiff","limitS":120}' 140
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
spread=0.0
try:
    runs=json.load(open("scripts/c01-times.json"))["runs"]
    for k in {(r["key"],r["part"],r.get("variant")) for r in runs}:
        m=[r["measuredS"] for r in runs if (r["key"],r["part"],r.get("variant"))==k and not r.get("install")]
        if len(m)>1: spread=max(spread,(max(m)-min(m))/min(m))
except Exception: pass
if b and b.get("firstTokenMs") and b.get("firstAudioMs"):
    ft,fa=p50([t["firstTokenMs"] for t in turns]),p50([t["firstAudioMs"] for t in turns])
    gate("first token p50 not worse than the C01 baseline",ft<=b["firstTokenMs"]*(1+spread),"%.0f ms against %.0f ms (spread %.2f)"%(ft,b["firstTokenMs"],spread))
    gate("first audio p50 not worse than the C01 baseline",fa<=b["firstAudioMs"]*(1+spread),"%.0f ms against %.0f ms"%(fa,b["firstAudioMs"]))
else:
    gate("a C01 baseline exists for %s"%base,False,"(run C01's turns part first)")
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
