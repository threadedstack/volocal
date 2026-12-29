#!/usr/bin/env bash
# per-model: python3 scripts/c01-model.py --list
# T05 lookup after a day summary and after a period summary (context plan 4.3, 4.9, 4.11), local path, one model per invocation. The five-week seed of
# validation/t05.sh is used (seeded here when absent). The gate of each lookup is a detail of one seeded
# exchange (its minutes, said by no other note, no fact line) that the summary covering it holds, picked after the summaries are written
# (`t05-seed.py pick`): for the day, a day shown by its day summary; for the period, a day shown by its period summary. For each of the two:
#   (i)   recall on, the summary shown: the reply uses the fact and the prompt holds it once, in the memory block, in no recall block and in no raw turn,
#         counted per block in the rendered prompt;
#   (ii)  recall off, the tool on, the summary cut from the block: `n` is set from `memory_state` (the measured block) to
#         `sys + rul + tools + T + (mem - the entries the 4.2 order cuts first, up to and including the summary) + the newest exchange + R`, rounded down
#         to a multiple of 256 as in c04-lookup.sh (a second load, read back), and `memory_state` (`preview`) must show that the block does not hold the
#         fact before the question is asked; the model calls `search_memory` in its own native format and the reply uses the fact;
#   (iii) the summary cut, recall on: the raw turn is found by recall (the fact in the recall block, not in the memory block).
# Usage: validation/t05-lookup.sh <model key>   (seeds and rolls up the five weeks itself when they are not on the phone; erases them on exit, as t03.sh does)
# covers: Volocal/Memory/RollupPlanner.swift Volocal/Memory/RollupJob.swift Volocal/LLM/ContextAssembler.swift Volocal/LLM/LocalLlamaProvider+Memory.swift Volocal/LLM/PromptFitter.swift
# covers: Volocal/Memory/MemoryBlock.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineMemory.swift Volocal/Memory/RecallBlock.swift Volocal/Tools/MemoryTool.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Debug/HarnessCommandsCompact.swift Volocal/Debug/HarnessCommandsRollup.swift
# covers: scripts/fixtures/t05-seed.py scripts/t05-seed.sh scripts/c01-model.py scripts/c01-lib.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/T05/<key>-lookup-*.json. Every setting the run changes is put back on every path out.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T05"; mkdir -p "$EV"
D=scripts/device.sh
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
RAW="${1:-}"
c01_resolve "${RAW%%+*}"
KEY="$RAW-lookup"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${T05_TURN_LIMIT_S:-120}"
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$KEY-$n.json" 2>&1; }
j() { python3 -I - "$EV/$KEY-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":$TURN_LIMIT}" $((TURN_LIMIT+20)); }
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
$D ensure >/dev/null 2>&1
read -r WANT WANTFP _ < "$ROOT/build/c01-installed.identity" 2>/dev/null || WANT=""
[ -n "$WANT" ] && [ "$(phone_identity)" = "$WANT" ] && [ "$(scripts/review.sh fingerprint)" = "$WANTFP" ] || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
c settings0 get_settings; c cfg0 llm_config '{}'; c saving0 timeline_saving '{}'
ckr_() { ck "$EV/$KEY-$1.json" "$2" "$3"; }
jx() { j "$@"; }
PARSED="$(python3 -I - "$EV/$KEY-settings0.json" "$EV/$KEY-saving0.json" "$EV/$KEY-cfg0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,cf,f=s(sys.argv[1]),s(sys.argv[2]),s(sys.argv[3]),sys.argv[4]
print("GREEDY0=%s" % ("true" if cf["temperature"]==0 else "false"))
print("WAIT0='%s'" % json.dumps(st.get("memory",{}).get("longestWaitSeconds") or "auto"))
print("MODE0=%s SAVING0=%s CAM0=%s RECALL0=%s CTX0='%s' TOK0=%s AUTO0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"],
      "true" if st["memory"]["autoRecall"] else "false", json.dumps(st.get("ctxByModelID",{}).get(f)), cf["maxTokens"], "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd timeline_erase >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd llm_config "{\"maxTokens\":$TOK0}" >/dev/null 2>&1
    [ "$GREEDY0" = true ] || $D cmd llm_config '{"greedy":false}' >/dev/null 2>&1   # sampling back as the first llm_config read it
    $D cmd set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}" >/dev/null 2>&1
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
# The wait the user accepts bounds what is read before the reply (plan 4.10): the check sets one that does not cut the exchange's rows, as t03 and c04-lookup-remote do.
$D cmd set_setting '{"key":"memory.longestWaitSeconds","value":60}' >/dev/null

# 1. The model at its automatic size, local only, recall on, a short reply; the seed of t05.sh is on the phone with its summaries.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
$D cmd timeline_saving '{"on":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":true}" >/dev/null
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":96,"greedy":true}'   # greedy, as t03 reads replies
$D cmd reset_chat >/dev/null
. scripts/t05-seed.sh
TAG="$KEY"; ROUTE=local
t05_ensure || fail=1
c ru rollup_state
ck "$EV/$KEY-ru.json" 'r["nothingDue"] and any(s["level"]==2 for s in r["summaries"]) and any(s["level"]==3 for s in r["summaries"])' "the five-week seed is on the phone with its day and period summaries (seeded here when absent)"
c eb embed_backlog '{"wait":true,"timeout":240}' 270
ck "$EV/$KEY-eb.json" 'r["backlog"]==0 and r["embedder"]["loaded"]' "every turn, note and summary has its search vector"
DAYFACT=""; PERFACT=""; Q_DAY=""; Q_PER=""; DAYCUT=""; PERCUT=""; Q_DAYC=""; Q_PERC=""; Q_DAYC2=""; Q_PERC2=""; DAYCUTSEQ=""; PERCUTSEQ=""

# The prompt changes at a step (4.4): the step is taken, its notes are waited for inside the app, and the next prompt carries the block at its highest levels.
# A step needs two exchanges in the window.
turn st1 "Say hello in one short sentence."; turn st2 "Say goodbye in one short sentence."
c cn compact_now '{"wait":300}' 340
ck "$EV/$KEY-cn.json" 'r.get("ok", True) is not False and "error" not in r' "the step was taken, so the block carries the summaries"
# The gate of each lookup: a detail of one seeded exchange (no fact line) that the summary covering it holds, and the question of that exchange.
c msq0 memory_state '{"preview":true}'
SEEDPY="$ROOT/scripts/fixtures/t05-seed.py"
for K in day period; do
  OUT="$(python3 -I "$SEEDPY" pick $K "$EV/$KEY-msq0.json" 2>"$EV/$KEY-pick-$K.txt")" && eval "$OUT" || { echo "FAIL ($K) the gate: $(cat "$EV/$KEY-pick-$K.txt")"; fail=1; }
done
echo "   gates: day ${DAYFACT:-none} ($Q_DAY), period ${PERFACT:-none} ($Q_PER); cut lookups: day ${DAYCUT:-none} (in its summary: ${DAYCUTINSUMMARY:-}), period ${PERCUT:-none} (in its summary: ${PERCUTINSUMMARY:-})"
# 2. (i) The summaries shown, recall on: the fact is once in the memory block, in no recall block and no raw turn.
if [ -n "$DAYFACT" ]; then
turn d1 "$Q_DAY"; c msd1 memory_state "{\"find\":\"$DAYFACT\"}"
ck "$EV/$KEY-d1.json" '"'"$DAYFACT"'" in r["reply"]' "(i, day summary) recall on: the reply uses the detail"
ck "$EV/$KEY-msd1.json" 'r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0 and r["find"]["rawTurns"]==0 and not any(e["level"]==1 and "'"$DAYFACT"'" in e["text"] for e in r["local"]["entries"])' "(i, day summary) the gate is in the prompt once, in the block's day summary, with no note under it shown, no recall block and no raw turn"
fi
if [ -n "$PERFACT" ]; then
turn p1 "$Q_PER"; c msp1 memory_state "{\"find\":\"$PERFACT\"}"
ck "$EV/$KEY-p1.json" '"'"$PERFACT"'" in r["reply"]' "(i, period summary) recall on: the reply uses the detail"
ck "$EV/$KEY-msp1.json" 'r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0 and r["find"]["rawTurns"]==0 and any(e["level"]==3 and "'"$PERFACT"'" in e["text"] for e in r["local"]["entries"]) and not any(e["level"]<3 and "'"$PERFACT"'" in e["text"] for e in r["local"]["entries"])' "(i, period summary) the frame number is in the prompt once, in the block's period summary (no day summary or note under it shown), no recall block and no raw turn"
fi

# 3. The window made too small so that the block cuts the summary, for one fact then the other: the second and third load.
cut_n() {   # $1 = the fact: n for a block that has cut every entry up to and including the one that holds it
  python3 -I - "$EV/$KEY-msc.json" "$1" "$2" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
seq=int(sys.argv[2]); need=int(sys.argv[3])
b=r["budget"]; blk=r["preview"]
facts=blk["facts"]
# Every entry and fact line is cut: the last fact line is the long filler (seeded just before, the newest of the facts, which the cut order reaches last, and
# longer than the room). A block is the part of the cut order after the cut and the filler does not fit the window, so the block holds nothing, the summaries
# included, and all that is left of the window is room:
# what the question needs (`need`: twice the tool result of its exchange and the question's own tokens, measured by the app), up to the next multiple of 256,
# which the context pads to.
gran=256
es_=blk["entries"]
if not any(e["first"]<=seq<=e["last"] for e in es_):
    sys.exit("no entry of the measured block covers seq %d (the block has %d entries, levels %s, rows %s)" % (seq, len(es_), sorted({e["level"] for e in es_}), (min(e["first"] for e in es_), max(e["last"] for e in es_)) if es_ else None))
base=b["sys"]+b["rul"]+b["tools"]+b["T"]+r["newestExchange"]+b["R"]
print(-(-(base+need)//gran)*gran)
PY
}
ROOMPERIOD=""; ROOMDAY=""; HITPERIOD=""; HITDAY=""
measure_rooms() {   # the room one question needs for the period and the day exchanges the cut lookups ask about, measured by the app
  # With the chat reset and the window not yet narrowed the app has room (the tool's bound does not bite) and shows no block that would leave the exchanges'
  # rows out: the tool result of each name, one whole hit, run back to back right after the reset. The room is twice a result (the recall block, or the
  # tool result, after the cut) and the tokens of the question: the (i) question's own `u` (read from the app after it was asked) and the suffix of the
  # recall-off question (a turn of the suffix alone, its saved row's tokens). A result must hold its name, or it is not the exchange that was measured.
  local kind q name tok uq us
  $D cmd reset_chat >/dev/null
  for kind in period day; do
    if [ "$kind" = period ]; then q="$Q_PERC"; else q="$Q_DAYC"; fi
    [ -n "$q" ] || continue
    name="${q%\?}"; name="${name##* }"
    c room-$kind memory_tool_run "{\"query\":\"$name\",\"limit\":1}"
    tok="$(j room-$kind 'r["tokens"] if "'"$name"'" in r["text"] else 0' 2>/dev/null)"
    if [ "${tok:-0}" -gt 0 ] 2>/dev/null; then printf -v "ROOM_$kind" %d $((2*tok)); printf -v "HIT_$kind" %d "$tok"; else echo "FAIL the room one question needs was not measured ($kind: the tool result for $name is empty or does not hold the name)"; fail=1; fi
  done
  turn sfx "Look it up in your memory."
  c bsfx budget_state '{"rows":12}'
  us="$(j bsfx 'max([x for x in r["rows"] if x["role"]=="user" and x["tokens"] is not None], key=lambda x: x["seq"])["tokens"]' 2>/dev/null)"
  for kind in period day; do
    if [ "$kind" = period ]; then uq="$(j msp1 'r["budget"]["u"]' 2>/dev/null)"; else uq="$(j msd1 'r["budget"]["u"]' 2>/dev/null)"; fi
    eval "tok=\${ROOM_$kind:-}"
    [ -n "$tok" ] || continue
    if [ "${uq:-0}" -gt 0 ] 2>/dev/null && [ "${us:-0}" -gt 0 ] 2>/dev/null; then
      echo "   room one question needs ($kind): $((tok+uq+us)) tokens (twice the tool result $((tok/2)), the question $uq, its suffix $us)"
      if [ "$kind" = period ]; then ROOMPERIOD=$((tok+uq+us)); HITPERIOD="$HIT_period"; else ROOMDAY=$((tok+uq+us)); HITDAY="$HIT_day"; fi
    else echo "FAIL the tokens of the question were not measured ($kind: question $uq, suffix $us)"; fail=1; fi
  done
}
seed_filler() {   # a fact line longer than the room, the newest of all facts: a window that cannot hold it holds no block, and what is left of it is room
  local w=$(( (ROOMPERIOD > ROOMDAY ? ROOMPERIOD : ROOMDAY) + 257 ))
  python3 -I - "$w" > "$EV/$KEY-filler.json" <<'PY'
import json,sys
words=" ".join("filler%d"%i for i in range(int(sys.argv[1])))
print(json.dumps({"turns":[{"role":"user","text":"A line for the long fact."},{"role":"assistant","text":"Noted."}],"facts":[{"text":"Filler line "+words,"turn":0}],"reset":False}))
PY
  $D cmd timeline_seed "$(cat "$EV/$KEY-filler.json")" 120 > "$EV/$KEY-fillerres.json" 2>&1
}
ask_cut() {   # $1 label, $2 fact, $3 recall-off question, $4 recall-on question
  local label="$1" fact="$2" q2="$3" q3="$4" seq="$5" t
  local room hit; if [ "$label" = period ]; then room="$ROOMPERIOD"; hit="$HITPERIOD"; else room="$ROOMDAY"; hit="$HITDAY"; fi
  seed_filler
  t="$(cut_n "$seq" "$room" 2>"$EV/$KEY-cutn-$label.txt")"
  [ -n "$t" ] || { echo "FAIL ($label) the window for the cut could not be set: $(cat "$EV/$KEY-cutn-$label.txt")"; fail=1; return; }
  echo "   n for the block that has cut the summary of $label: $t (from memory_state)"
  # The window is set from the measurement, then the room is read from the app before the question; when it is short the window grows by the deficit (the
  # filler keeps the block empty) until free cells and the ceiling hold the room the question needs, or the line fails by name.
  $D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
  local fc ce prev=-1000000
  while :; do
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$t}}" >/dev/null
    c sel-$label select_model "{\"id\":\"$FILE\",\"force\":true}" 300
    c bg-$label bg_state
    ck "$EV/$KEY-bg-$label.json" 'r["nCtx"]>0' "the model reloaded at n=$(j bg-$label 'r["nCtx"]') (asked $t, the context pads to a multiple of 256)"
    c rp2-$label recall_probe "{\"text\":\"$q2\",\"survey\":5}"
    fc="$(j rp2-$label 'r["freeCells"]' 2>/dev/null)"; ce="$(j rp2-$label 'r["ceiling"]' 2>/dev/null)"
    [ -n "$fc" ] && [ -n "$ce" ] || { echo "FAIL ($label) the recall probe did not report free cells and a ceiling: $(head -c 200 "$EV/$KEY-rp2-$label.json")"; fail=1; return; }
    # The ceiling is min(free cells, floor(v x w)) (RecallBudget.swift:46): it bounds the recall block only, so it is compared with the recall hit's own tokens;
    # the free cells carry the larger need of (ii) (twice the tool result and the question).
    if [ "$fc" -ge "$room" ]; then
      [ "$ce" -ge "$hit" ] && break
      echo "FAIL ($label) the recall ceiling $ce is under the $hit tokens of the recall hit although the free cells are $fc: the wait the user accepts (read speed x wait) binds it"; fail=1; return
    fi
    [ "$fc" -gt "$prev" ] || { echo "FAIL ($label) the free cells did not grow with the window ($fc, was $prev, at n=$t)"; fail=1; return; }
    prev="$fc"; t=$((t + ((room - fc + 255) / 256) * 256))
  done
  c pre-$label memory_state "{\"preview\":true}"
  ck "$EV/$KEY-pre-$label.json" '"'"$fact"'" not in json.dumps(r["preview"].get("entries",[]))' "before the question: the block the next prompt would carry does not hold the fact ($label)"
  ckr_ rp2-$label 'r["freeCells"]>=int("'"$room"'") and r["ceiling"]>=int("'"$hit"'")' "(ii, $label) the room one question needs is there before it is asked (free cells $fc of $room, recall ceiling $ce of $hit)"
  ckr_ rp2-$label 'len(r["termRows"])+len(r["gapRows"])>=1' "(ii, $label) the recall gate passes a row for the question (term rows $(jx rp2-$label 'len(r["termRows"])'), gap rows $(jx rp2-$label 'len(r["gapRows"])'), free cells $(jx rp2-$label 'r["freeCells"]'))"
  turn t2-$label "$q2"
  c rows-$label timeline_rows '{"last":8}'
  ck "$EV/$KEY-rows-$label.json" 'any(x["role"]=="tool" and x.get("tool")=="search_memory" for x in r["rows"])' "(ii, $label) recall off: the model called search_memory (a tool row of the exchange)"
  ck "$EV/$KEY-t2-$label.json" '"'"$fact"'" in r["reply"]' "(ii, $label) the reply uses the fact the tool returned"
  $D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
  seed_filler   # the answer of (ii) was saved with its number as a note and a fact line; a newer filler cuts them too (the block is what follows it)
  $D cmd reset_chat >/dev/null   # the window is empty again, as it was for (ii): the room is the room of the first question
  c rp3-$label recall_probe "{\"text\":\"$q3\",\"survey\":5}"
  ckr_ rp3-$label 'r["freeCells"]>=int("'"$room"'") and r["ceiling"]>=int("'"$hit"'")' "(iii, $label) the room one question needs is there before it is asked (free cells $(jx rp3-$label 'r["freeCells"]') of $room, recall ceiling $(jx rp3-$label 'r["ceiling"]') of $hit)"
  ckr_ rp3-$label 'len(r["termRows"])+len(r["gapRows"])>=1' "(iii, $label) the recall gate passes a row for the question (term rows $(jx rp3-$label 'len(r["termRows"])'), gap rows $(jx rp3-$label 'len(r["gapRows"])'), free cells $(jx rp3-$label 'r["freeCells"]'))"
  turn t3-$label "$q3"; c ms3-$label memory_state "{\"find\":\"$fact\"}"
  ck "$EV/$KEY-t3-$label.json" '"'"$fact"'" in r["reply"]' "(iii, $label) the summary cut, recall on: the reply uses the fact from the raw turn"
  ck "$EV/$KEY-ms3-$label.json" 'r["find"]["memoryBlock"]==0 and r["find"]["recallBlocks"]>=1' "(iii, $label) the fact is in the recall block and not in the memory block"
}
measure_rooms
# The notes of the exchanges just asked (they repeat the fact) are written in the break: the block is measured with them, as the questions of (ii) and (iii) see it.
$D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1
c msc memory_state '{"preview":true}'
[ -n "$PERCUT" ] && [ -n "$ROOMPERIOD" ] && ask_cut period "$PERCUT" "$Q_PERC2" "$Q_PERC" "$PERCUTSEQ"
# Back to the automatic size for the second measurement of the block, then the day summary (every entry cut).
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
c sel-auto select_model "{\"id\":\"$FILE\",\"force\":true}" 300
$D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1
c msc memory_state '{"preview":true}'
[ -n "$DAYCUT" ] && [ -n "$ROOMDAY" ] && ask_cut day "$DAYCUT" "$Q_DAYC2" "$Q_DAYC" "$DAYCUTSEQ"
exit $fail
