#!/usr/bin/env bash
# T05 (context plan 4.3, 4.5) on the iPhone, one model per invocation: the scheduled compaction of the kept history, local path.
#   The seed is five weeks (scripts/fixtures/t05-seed.py): ten days with three exchanges each, one further day of real size (so many notes that their
#   total is over the model's capacity `c`, so the cut into consecutive parts runs on the phone), their notes, facts and vectors, a name, a number and a
#   plan planted in week 1, and one seeded day left without notes, so that one real note job, one day job and the period jobs all run on the phone.
#   The app runs injected turns with short breaks until `rollup_state` reports nothing due:
#     a day summary for every finished day and a period summary for both finished 2-week periods, each shorter than its source, passing the checks,
#     each citing its span; the day of real size is cut into consecutive parts; the raw turns and the notes are unchanged;
#     with automatic recall off the week-1 items are answered from the memory block; turns during the roll-up jobs meet the first-token target.
# Usage: validation/t05.sh <model key>   (scripts/c01-model.py --list)
# covers: Volocal/Memory/RollupPlanner.swift Volocal/Memory/RollupJob.swift Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/LLM/CompactionJob.swift Volocal/LLM/NoteWriters.swift Volocal/LLM/ContextAssembler.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LocalLlamaProvider+Memory.swift
# covers: Volocal/Memory/MemoryBlock.swift Volocal/Memory/MemoryContext.swift Volocal/Memory/TimelineMemory.swift Volocal/Memory/TimelineSearch.swift Volocal/App/SettingsStore.swift
# covers: Volocal/Settings/MemorySettingsView.swift Volocal/Debug/HarnessCommandsRollup.swift Volocal/Debug/HarnessCommandsTimeline.swift Volocal/Debug/HarnessCommandsCompact.swift
# covers: scripts/fixtures/t05-seed.py scripts/fixtures/t05-recall-refit.py docs/ai/evidence/T03/calibration.json scripts/c01-model.py scripts/c01-lib.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/T05/<key>-*.json. Every setting the run changes is put back on every path out.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T05"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
RAW="${1:-}"
c01_resolve "${RAW%%+*}"
KEY="$RAW"
SEED=scripts/fixtures/t05-seed.py
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${T05_TURN_LIMIT_S:-120}"
ROLLUP_LIMIT="${T05_ROLLUP_LIMIT_S:-420}"   # the longest the run waits for every summary to be written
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
  $D cmd rollup_clock '{}' >/dev/null 2>&1
  $D cmd timeline_erase >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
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

# 1. The model at its loaded size, local only, recall off so only the memory block can supply an old fact, a short reply. Summaries are written with
#    Auto-compact off too; it is on here so the block carries them.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
$D cmd timeline_saving '{"on":true}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$FILE\",\"value\":true}" >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":96}'
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
$D cmd rollup_clock '{}' >/dev/null

# 2. `c`, the capacity of this model's notes: the shipped calibration when the model has one, otherwise what one real note of a real exchange passes with.
CAL="$(python3 -I - "$BASEKEY" <<'PY'
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
print(int(m.get("noteChunkTokens") or 0))
PY
)"
if [ "$CAL" = 0 ]; then
  turn w1 "Today I walked for 40 minutes."
  for _ in $(seq 1 18); do
    $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
    c ms00 memory_state
    [ "$(j ms00 'r["notes"]')" -ge 1 ] 2>/dev/null && break
  done
  C="$(j ms00 'max([v for v in r["noteJob"]["c"].values() if v] or [0])')"
else C="$CAL"; fi
[ "${C:-0}" -gt 0 ] || { echo "FAIL no capacity c is known for $BASEKEY (no calibration, and no note passed on the phone)"; exit 1; }
echo "== $BASEKEY c=$C tokens"
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null

# 3. The five weeks are seeded (their notes and facts with them); the embedding job gives every row its vector in the breaks.
python3 -I $SEED seed "$C" local > "$EV/$KEY-seed.json"
N="$(python3 -I -c "import json;print(len(json.load(open('$EV/$KEY-seed.json'))))")"
for i in $(seq 0 $((N-1))); do
  python3 -I -c "import json;print(json.dumps(json.load(open('$EV/$KEY-seed.json'))[$i]))" > "$ROOT/build/t05-seed-$i.json"
  c seed$i timeline_seed "$(cat "$ROOT/build/t05-seed-$i.json")" 300
done
c ts0 timeline_state; c ms0 memory_state
cp "$EV/$KEY-ms0.json" "$EV/$KEY-memory-before.json"; cp "$EV/$KEY-ts0.json" "$EV/$KEY-timeline-before.json"
ck "$EV/$KEY-ms0.json" 'r["notes"]>0 and r["summaries"]==0 and r["facts"]>=3' "the five weeks are seeded with their notes ($(j ms0 'r["notes"]')) and facts ($(j ms0 'r["facts"]')), no summary yet"
TURNS0="$(j ts0 'r["turns"]')"

# 4. The jobs run in the breaks: real turns with short breaks until nothing is due. The turns that arrive while a roll-up job runs are the interrupt test.
turn k0 "Say hello in one short sentence."
DONE=0; t0=$SECONDS; I=0
while [ $((SECONDS-t0)) -lt "$ROLLUP_LIMIT" ]; do
  c ru rollup_state '{"poke":true}'
  if [ "$(j ru 'r["nothingDue"]')" = "true" ] && [ "$(j ru 'r["accepted"]')" -ge 1 ] 2>/dev/null; then DONE=1; break; fi
  I=$((I+1)); turn k$I "Tell me one small thing about the number $((I+10)), in one short sentence."
  $D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1
done
ck "$EV/$KEY-ru.json" '"'"$DONE"'"=="1"' "the jobs ran until nothing is due ($(j ru 'r["accepted"]') summaries written, rejections $(j ru 'r["rejections"]'), failures $(j ru 'r["failures"]'))"
c ts1 timeline_state; c ms1 memory_state; c ru2 rollup_state
cp "$EV/$KEY-ru.json" "$EV/$KEY-rollup.json"; cp "$EV/$KEY-ms1.json" "$EV/$KEY-memory.json"; cp "$EV/$KEY-ts1.json" "$EV/$KEY-timeline-after.json"
python3 -I $SEED verify "$EV" "$KEY-" 2>&1 | sed "s#^#  #" | tee "$EV/$KEY-verify.txt"
[ "${PIPESTATUS[0]}" = 0 ] || fail=1
# The notes of the unnoted day were written by the real note job, then its day summary, then the period summaries: what ran, in order.
python3 -I - "$EV/$KEY-ru.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
for x in r["jobs"]: print("  job level %s %s %s: source %s tokens -> %s, %.1f s, %s%s" % (x["level"],x["input"],"part" if x["part"] else "whole",x["sourceTokens"],x.get("summaryTokens","rejected: "+str(x.get("rejection"))),x["seconds"],x["route"],"" ))
PY

# 5. Written once: a second look changes nothing.
c ru3 rollup_state '{"poke":true}'; $D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1; c ru4 rollup_state
python3 -I - "$EV/$KEY-ru2.json" "$EV/$KEY-ru4.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
a,b=ld(sys.argv[1]),ld(sys.argv[2])
ok=[(s["id"],s["first"],s["last"],s["tokens"]) for s in a["summaries"]]==[(s["id"],s["first"],s["last"],s["tokens"]) for s in b["summaries"]] and a["accepted"]==b["accepted"]
print(("PASS " if ok else "FAIL ")+"a summary is written once and never rewritten (%d summaries, %d written, unchanged on a second look)"%(len(b["summaries"]),b["accepted"]))
sys.exit(0 if ok else 1)
PY

# 6. With automatic recall off the week-1 items are answered from the memory block (its facts and the summaries), once, in no recall block.
turn q1 "What is my name and where do I live?"
c msq1 memory_state '{"find":"Dana"}'
ck "$EV/$KEY-q1.json" '"dana" in r["reply"].lower()' "the name from week 1 is answered"
ck "$EV/$KEY-msq1.json" 'r["find"]["memoryBlock"]>=1 and r["find"]["recallBlocks"]==0' "and it comes from the memory block, with recall off"
turn q2 "What is my locker number?"
ck "$EV/$KEY-q2.json" '"4417" in r["reply"]' "the number from week 1 is answered"
turn q3 "Where are we flying in March?"
ck "$EV/$KEY-q3.json" '"lisbon" in r["reply"].lower()' "the plan from week 1 is answered"
c msq3 memory_state
ck "$EV/$KEY-msq3.json" 'max([e["level"] for e in r["local"]["entries"]] or [0])>=2' "the block carries summaries (levels $(j msq3 'sorted({e["level"] for e in r["local"]["entries"]})'))"

# 6b. The recall fit re-run on the five-week seed with the phone's own vectors: the committed cut applied unchanged, a cut fitted again, and the
#     distribution of block sizes, in docs/ai/evidence/T05/calibration.json.
c eb embed_backlog '{"wait":true,"timeout":240}' 270
ck "$EV/$KEY-eb.json" 'r["backlog"]==0 and r["embedder"]["loaded"]' "every seeded turn, note and summary has its search vector"
python3 scripts/fixtures/t05-recall-refit.py args "$EV/$KEY-seed.json" > "$ROOT/build/t05-embed-args.json"
c dump embed_dump "$(cat "$ROOT/build/t05-embed-args.json")" 600
python3 scripts/fixtures/t05-recall-refit.py fit "$EV/$KEY-seed.json" "$EV/$KEY-dump.json" "$EV/calibration.json" "$C" | sed "s#^#  #"
ck "$EV/calibration.json" 'r["vectors"]=="phone" and r["rows"]>0' "the recall fit was re-run on the five-week seed: cut $(python3 -I -c "import json;print(json.load(open('$EV/calibration.json'))['committedCut'])") at ${C} tokens of c, refit $(python3 -I -c "import json;print(json.load(open('$EV/calibration.json'))['refitCut'])")"

# 7. Turns during the roll-up jobs meet the target: new summaries are made due by moving the clock a month on, and spoken turns are spoken while they run.
c clk rollup_clock '{"daysAhead":40}'
V="$(python3 -I - "$BASEKEY" <<'PY'
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
print((m.get("baseline") or {}).get("firstTokenMs") or 0)
PY
)"
Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence.")
for i in 0 1 2; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/t05-q$i.aiff)" --destination Documents/t05-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done
for i in 0 1 2; do c sp$i bg_turn "{\"audio\":\"t05-q$i.aiff\",\"limitS\":120}" 140; done
python3 -I - "$EV" "$KEY" "$V" <<'PY' || fail=1
import json,sys
ev,key,base=sys.argv[1:4]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
ts=[ld(f"sp{i}") for i in range(3)]
ok=all(t["firstAudioMs"]>0 and t["firstTokenMs"]>0 for t in ts) and all(t["underruns"]==0 for t in ts)
print(("PASS " if ok else "FAIL ")+"spoken turns while the roll-up jobs run reach first audio without underruns: "+"; ".join("%.0f/%.0f ms"%(t["firstTokenMs"],t["firstAudioMs"]) for t in ts))
b=float(base)
if b:
    # The tolerance is the measured run-to-run spread of the C01 baseline, as in c04.sh.
    spread=0.0
    try:
        runs=json.load(open("scripts/c01-times.json"))["runs"]
        for k in {(r["key"],r["part"],r.get("variant")) for r in runs}:
            m=[r["measuredS"] for r in runs if (r["key"],r["part"],r.get("variant"))==k and not r.get("install")]
            if len(m)>1: spread=max(spread,(max(m)-min(m))/min(m))
    except Exception: pass
    worst=max(t["firstTokenMs"] for t in ts)
    gate=worst<=b*(1+spread)
    print(("PASS " if gate else "FAIL ")+"first token of the turns that follow a roll-up job against the model's baseline %.0f ms (worst %.0f ms, spread %.2f)"%(b,worst,spread)); ok&=gate
else:
    print("FAIL a C01 baseline exists for %s (run C01's turns part first)"%base); ok=False
sys.exit(0 if ok else 1)
PY
exit $fail
