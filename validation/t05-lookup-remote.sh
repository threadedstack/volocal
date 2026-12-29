#!/usr/bin/env bash
# T05 lookup after a day summary and after a period summary (context plan 4.3, 4.9, 4.11) on the remote path: the lookup scenario of
# validation/t05-lookup.sh with the window the Mac's llama-server reports. The seed and summaries of validation/t05-remote.sh are on the phone. For the day and for the period, the gate is a detail of one seeded exchange (its
# minutes, said by no other note, no fact line) that the summary covering it holds, picked after the summaries are written (`t05-seed.py pick`), with that exchange's question. For each:
#   (i)   recall on, the summary shown: the reply uses the fact and the request the server received holds it once, in the system message's memory block,
#         in no recall block and in no other message;
#   (ii)  recall off, the tool on, the summary cut from the block: the Mac's llama-server is restarted (on its own port, so no other check's server is
#         touched) with a window computed from `memory_state`, as `n` is for the local path: `sys + rul + tools + T + (mem - the entries cut up to and
#         including the summary) + the newest exchange + R` rounded down to a multiple of 256, which the server reports and `budget_state` reads back;
#         the request's memory block must not hold the fact: the model calls `search_memory` and the reply uses the fact;
#   (iii) the summary cut, recall on: the raw turn is found by recall.
# covers: scripts/t05-seed.sh Volocal/LLM/RemoteHistoryCut.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMManager.swift Volocal/LLM/ContextAssembler.swift Volocal/Memory/MemoryBlock.swift
# covers: Volocal/Memory/RollupPlanner.swift Volocal/Memory/RollupJob.swift Volocal/Memory/TimelineSearch.swift Volocal/Tools/MemoryTool.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Debug/HarnessCommandsCompact.swift scripts/fixtures/t05-seed.py scripts/mac-llm-server.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet (a server of its own on port 8081). Evidence -> docs/ai/evidence/T05/remote-lookup-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T05"; mkdir -p "$EV"
D=scripts/device.sh
HOST=100.119.72.125
PORT="${T05_REMOTE_PORT:-8081}"
BASE=http://$HOST:$PORT
SRV="env VOLOCAL_LLM_PORT=$PORT scripts/mac-llm-server.sh"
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
# The server of this check: its window is `VOLOCAL_LLM_CTX` split across its two slots, so a slot's window is half of it (a multiple of 256 here).
serve() { $SRV stop >/dev/null 2>&1; env VOLOCAL_LLM_PORT=$PORT VOLOCAL_LLM_CTX=$((2*$1)) scripts/mac-llm-server.sh start >/dev/null 2>&1; curl -sf "$BASE/v1/models" >/dev/null; }
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
$D ensure >/dev/null 2>&1
read -r WANT WANTFP _ < "$ROOT/build/c01-installed.identity" 2>/dev/null || WANT=""
[ -n "$WANT" ] && [ "$(phone_identity)" = "$WANT" ] && [ "$(scripts/review.sh fingerprint)" = "$WANTFP" ] || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c settings0 get_settings; c cfg0 llm_config '{}'
ckr_() { ckr "$@"; }
jx() { jr "$@"; }
PARSED="$(python3 -I - "$EV/remote-lookup-settings0.json" "$EV/remote-lookup-cfg0.json" <<'PY'
import json,sys
st=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
f=st["activeModelID"]
print("MODE0=%s CAM0=%s RECALL0=%s MODEL0=%s AUTO0=%s" % (st["llm"]["mode"], st["camera"]["mode"], "true" if st["memory"]["autoRecall"] else "false", f,
      "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
print("REMOTE0='%s'" % json.dumps(st["llm"]["remote"]))
print("WAIT0='%s'" % json.dumps(st.get("memory",{}).get("longestWaitSeconds") or "auto"))
print("GREEDY0=%s" % ("true" if (lambda d:d.get("result",d))(json.load(open(sys.argv[2])))["temperature"]==0 else "false"))
PY
)" || { echo "FAIL cannot read the settings to put back"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  [ "$GREEDY0" = true ] || $D cmd llm_config '{"greedy":false}' >/dev/null 2>&1   # sampling back as the first llm_config read it
  $D cmd set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}" >/dev/null 2>&1
  $SRV stop >/dev/null 2>&1
  $D cmd timeline_erase >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1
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
# The wait the user accepts bounds what is read before the reply (plan 4.10): the check sets one that does not cut the exchange's rows, as c04-lookup-remote does.
$D cmd set_setting '{"key":"memory.longestWaitSeconds","value":60}' >/dev/null
$D cmd llm_config '{"greedy":true}' >/dev/null   # replies are read for a fact, as t03 and c04-lookup-remote do
# The measured block, from the local prompt at its automatic size (it shows everything): the terms of the budget and each entry's size.
$D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null
$D cmd reset_chat >/dev/null
. scripts/t05-seed.sh
TAG=remote-lookup; ROUTE=remote; BASEKEY=remote
$D cmd set_remote "{\"baseURL\":\"http://$HOST:8080/v1\",\"modelName\":\"local\"}" >/dev/null
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
t05_ensure || fail=1
# The remote request's block changes at a step (4.4): the step is taken, its notes are waited for inside the app.
# A step needs two exchanges in the window.
turn st1 "Say hello in one short sentence."; turn st2 "Say goodbye in one short sentence."
c cn compact_now '{"wait":300}' 340
ckr cn 'r.get("ok", True) is not False and "error" not in r' "the step was taken, so the remote block carries the summaries"
turn st3 "Say thanks in one short sentence."   # the next remote request carries the stepped block
$D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null
c ru rollup_state
ckr ru 'r["nothingDue"] and any(s["level"]==2 for s in r["summaries"]) and any(s["level"]==3 for s in r["summaries"])' "the five-week seed is on the phone with its summaries written by the remote model (seeded here when absent)"
c eb embed_backlog '{"wait":true,"timeout":240}' 270
ckr eb 'r["backlog"]==0 and r["embedder"]["loaded"]' "every turn, note and summary has its search vector"
turn w0 "Say hello in one short sentence."
c msc memory_state '{"preview":true}'
ckr msc 'r["preview"]["shown"]' "the block of the local prompt is measured ($(jr msc 'r["mem"]') tokens)"
DAYFACT=""; PERFACT=""; Q_DAY=""; Q_PER=""; DAYCUT=""; PERCUT=""; Q_DAYC=""; Q_PERC=""; Q_DAYC2=""; Q_PERC2=""; DAYCUTSEQ=""; PERCUTSEQ=""
SEEDPY="$ROOT/scripts/fixtures/t05-seed.py"
for K in day period; do
  OUT="$(python3 -I "$SEEDPY" pick $K "$EV/remote-lookup-msc.json" remote 2>"$EV/remote-lookup-pick-$K.txt")" && eval "$OUT" || { echo "FAIL ($K) the gate: $(cat "$EV/remote-lookup-pick-$K.txt")"; fail=1; }
done
echo "   gates: day ${DAYFACT:-none} ($Q_DAY), period ${PERFACT:-none} ($Q_PER); cut lookups: day ${DAYCUT:-none} (in its summary: ${DAYCUTINSUMMARY:-}), period ${PERCUT:-none} (in its summary: ${PERCUTINSUMMARY:-})"

# (i) The summaries shown, recall on: once in the request's memory block.
one_request() {   # $1 label, $2 fact, $3 question
  turn $1 "$3"; c b$1 last_remote_body '{}'; c u$1 budget_state
  python3 -I - "$EV/remote-lookup-$1.json" "$EV/remote-lookup-b$1.json" "$2" "$1" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
q,b,fact,label=ld(sys.argv[1]),ld(sys.argv[2]),sys.argv[3],sys.argv[4]
msgs=json.loads(b["body"])["messages"]
sysmsg=msgs[0]["content"]; last=msgs[-1]["content"]
others=[m["content"] if isinstance(m["content"],str) else json.dumps(m["content"]) for m in msgs[1:-1]]
newest=last if isinstance(last,str) else json.dumps(last)
ok=True
def gate(n,c):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+n)
gate("(i, %s) the reply uses the fact"%label,fact in q["reply"])
gate("(i, %s) the fact is in the system message's memory block"%label,"Earlier:" in sysmsg and sysmsg.count(fact)>=1)
gate("(i, %s) and in no other message and no recall block"%label,sum(m.count(fact) for m in others)==0 and newest.count(fact)==0)
sys.exit(0 if ok else 1)
PY
}
full_n() {   # the window that holds the whole block with the newest exchange, to the next multiple of 256 above
  python3 -I - "$EV/remote-lookup-msc.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
b=r["budget"]; blk=r["preview"]
need=b["sys"]+b["rul"]+b["tools"]+b["T"]+blk["tokens"]+r["newestExchange"]+b["R"]
print(((need//256)+2)*256)
PY
}
use_window() {   # $1 = the slot window the Mac's server reports
  serve "$1" || { echo "FAIL the Mac's llama-server did not start with window $1"; exit 1; }
  $D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
  $D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
  c bud$1 budget_state '{"refresh":true}'
  ckr bud$1 'r["path"]=="remote" and r["windowSource"]=="server" and r["n"]==int("'"$1"'")' "the remote window is the one the server reports ($1)"
}
FULL="$(full_n)"
use_window "$FULL"
[ -n "$DAYFACT" ] && one_request d1 "$DAYFACT" "$Q_DAY"
[ -n "$PERFACT" ] && one_request p1 "$PERFACT" "$Q_PER"

# (ii) and (iii): the summary cut, at a window the server reports and the measured block sets.
cut_n() {
  python3 -I - "$EV/remote-lookup-msc.json" "$1" "$2" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
seq=int(sys.argv[2]); need=int(sys.argv[3])
b=r["budget"]; blk=r["remote"]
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
    tok="$(jr room-$kind 'r["tokens"] if "'"$name"'" in r["text"] else 0' 2>/dev/null)"
    if [ "${tok:-0}" -gt 0 ] 2>/dev/null; then printf -v "ROOM_$kind" %d $((2*tok)); printf -v "HIT_$kind" %d "$tok"; else echo "FAIL the room one question needs was not measured ($kind: the tool result for $name is empty or does not hold the name)"; fail=1; fi
  done
  turn sfx "Look it up in your memory."
  c bsfx budget_state '{"rows":12}'
  us="$(jr bsfx 'max([x for x in r["rows"] if x["role"]=="user" and x["tokens"] is not None], key=lambda x: x["seq"])["tokens"]' 2>/dev/null)"
  for kind in period day; do
    if [ "$kind" = period ]; then uq="$(jr up1 'r["u"]' 2>/dev/null)"; else uq="$(jr ud1 'r["u"]' 2>/dev/null)"; fi
    eval "tok=\${ROOM_$kind:-}"
    [ -n "$tok" ] || continue
    if [ "${uq:-0}" -gt 0 ] 2>/dev/null && [ "${us:-0}" -gt 0 ] 2>/dev/null; then
      echo "   room one question needs ($kind): $((tok+uq+us)) tokens (twice the tool result $((tok/2)), the question $uq, its suffix $us)"
      if [ "$kind" = period ]; then ROOMPERIOD=$((tok+uq+us)); HITPERIOD="$HIT_period"; else ROOMDAY=$((tok+uq+us)); HITDAY="$HIT_day"; fi
    else echo "FAIL the tokens of the question were not measured ($kind: question $uq, suffix $us)"; fail=1; fi
  done
}
seed_filler() {   # a fact line longer than the room, the newest of all facts: a window that cannot hold it holds no block, and what is left of it is room
  FILLN=$((${FILLN:-0}+1))   # each filler line is its own text: a repeat of an earlier fact line is dropped by the store (MemoryFact.key)
  local w=$(( (ROOMPERIOD > ROOMDAY ? ROOMPERIOD : ROOMDAY) + 257 ))
  python3 -I - "$w" "$FILLN" > "$EV/remote-lookup-filler.json" <<'PY'
import json,sys
words=" ".join("filler%d"%i for i in range(int(sys.argv[1])))
print(json.dumps({"turns":[{"role":"user","text":"A line for the long fact."},{"role":"assistant","text":"Noted."}],"facts":[{"text":"Filler line %s "%sys.argv[2]+words,"turn":0}],"reset":False}))
PY
  $D cmd timeline_seed "$(cat "$EV/remote-lookup-filler.json")" 120 > "$EV/remote-lookup-fillerres.json" 2>&1
}
ask_cut() {
  local label="$1" fact="$2" q2="$3" q3="$4" seq="$5" t
  local room hit; if [ "$label" = period ]; then room="$ROOMPERIOD"; hit="$HITPERIOD"; else room="$ROOMDAY"; hit="$HITDAY"; fi
  seed_filler
  t="$(cut_n "$seq" "$room" 2>"$EV/remote-lookup-cutn-$label.txt")"
  [ -n "$t" ] || { echo "FAIL ($label) the window for the cut could not be set: $(cat "$EV/remote-lookup-cutn-$label.txt")"; fail=1; return; }
  echo "   window for the block that has cut the summary of $label: $t (from memory_state)"
  # The window is set from the measurement, then the room is read from the app before the question; when it is short the window grows by the deficit (the
  # filler keeps the block empty) until free cells and the ceiling hold the room the question needs, or the line fails by name.
  $D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
  local fc ce prev=-1000000
  turn stx1-$label "Say hi in one short sentence."; turn stx2-$label "Say bye in one short sentence."   # a step needs two exchanges in the window
  while :; do
    use_window "$t"
    # The request's block changes at a step (4.4): the step at this window rebuilds it without the cut summary.
    c cnx-$label compact_now '{"wait":300}' 340
    ckr cnx-$label 'r.get("ok", True) is not False and "error" not in r' "($label) the step at this window was taken ($(jr cnx-$label 'r.get("how", r.get("error"))'))"
    c rp2-$label recall_probe "{\"text\":\"$q2\",\"survey\":5}"
    fc="$(jr rp2-$label 'r["freeCells"]' 2>/dev/null)"; ce="$(jr rp2-$label 'r["ceiling"]' 2>/dev/null)"
    [ -n "$fc" ] && [ -n "$ce" ] || { echo "FAIL ($label) the recall probe did not report free cells and a ceiling: $(head -c 200 "$EV/remote-lookup-rp2-$label.json")"; fail=1; return; }
    # The ceiling is min(free cells, floor(v x w)) (RecallBudget.swift:46): it bounds the recall block only, so it is compared with the recall hit's own tokens;
    # the free cells carry the larger need of (ii) (twice the tool result and the question).
    if [ "$fc" -ge "$room" ]; then
      [ "$ce" -ge "$hit" ] && break
      echo "FAIL ($label) the recall ceiling $ce is under the $hit tokens of the recall hit although the free cells are $fc: the wait the user accepts (read speed x wait) binds it"; fail=1; return
    fi
    [ "$fc" -gt "$prev" ] || { echo "FAIL ($label) the free cells did not grow with the window ($fc, was $prev, at n=$t)"; fail=1; return; }
    prev="$fc"; t=$((t + ((room - fc + 255) / 256) * 256))
  done
  ckr_ rp2-$label 'r["freeCells"]>=int("'"$room"'") and r["ceiling"]>=int("'"$hit"'")' "(ii, $label) the room one question needs is there before it is asked (free cells $fc of $room, recall ceiling $ce of $hit)"
  ckr_ rp2-$label 'len(r["termRows"])+len(r["gapRows"])>=1' "(ii, $label) the recall gate passes a row for the question (term rows $(jx rp2-$label 'len(r["termRows"])'), gap rows $(jx rp2-$label 'len(r["gapRows"])'), free cells $fc)"
  turn t2-$label "$q2"
  c rows-$label timeline_rows '{"last":8}'
  ckr rows-$label 'any(x["role"]=="tool" and x.get("tool")=="search_memory" for x in r["rows"])' "(ii, $label) recall off: the model called search_memory"
  ckr t2-$label '"'"$fact"'" in r["reply"]' "(ii, $label) the reply uses the fact the tool returned"
  c bt2-$label last_remote_body '{}'
  ckr bt2-$label '"'"$fact"'" not in json.loads(r["body"])["messages"][0]["content"]' "(ii, $label) the request's memory block does not hold the fact"
  $D cmd set_setting '{"key":"memory.autoRecall","value":true}' >/dev/null
  # The answer of (ii) was saved with its number as a note and a fact line, newer than the filler: a newer filler cuts them too (the block is what follows it),
  # and the step rebuilds the request's block without them.
  seed_filler
  turn sty1-$label "Say hi in one short sentence."; turn sty2-$label "Say bye in one short sentence."   # a step needs two exchanges in the window (the earlier step left fewer)
  c cny-$label compact_now '{"wait":300}' 340
  ckr cny-$label 'r.get("ok", True) is not False and "error" not in r' "($label) the step before (iii) was taken ($(jr cny-$label 'r.get("how", r.get("error"))'))"
  $D cmd reset_chat >/dev/null   # the window is empty again, as it was for (ii): the room is the room of the first question
  c rp3-$label recall_probe "{\"text\":\"$q3\",\"survey\":5}"
  ckr_ rp3-$label 'r["freeCells"]>=int("'"$room"'") and r["ceiling"]>=int("'"$hit"'")' "(iii, $label) the room one question needs is there before it is asked (free cells $(jx rp3-$label 'r["freeCells"]') of $room, recall ceiling $(jx rp3-$label 'r["ceiling"]') of $hit)"
  turn t3-$label "$q3"
  ckr t3-$label '"'"$fact"'" in r["reply"]' "(iii, $label) the summary cut, recall on: the reply uses the fact from the raw turn"
  c bt3-$label last_remote_body '{}'
  ckr bt3-$label '"'"$fact"'" not in json.loads(r["body"])["messages"][0]["content"] and any("'"$fact"'" in (m["content"] if isinstance(m["content"],str) else json.dumps(m["content"])) for m in json.loads(r["body"])["messages"][1:])' "(iii, $label) the fact is in the recall block and not in the memory block"
}
measure_rooms
[ -n "$PERCUT" ] && [ -n "$ROOMPERIOD" ] && ask_cut period "$PERCUT" "$Q_PERC2" "$Q_PERC" "$PERCUTSEQ"
[ -n "$DAYCUT" ] && [ -n "$ROOMDAY" ] && ask_cut day "$DAYCUT" "$Q_DAYC2" "$Q_DAYC" "$DAYCUTSEQ"
exit $fail
