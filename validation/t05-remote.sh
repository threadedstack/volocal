#!/usr/bin/env bash
# T05 (context plan 4.3) on the remote path: the remote model writes the notes and the day and period summaries for the same five-week seed as
# validation/t05.sh (scripts/fixtures/t05-seed.py, its replies saved as answered by the remote model). Each summary is shorter than its source, passes the
# same checks (whole sentences, every number present in the source, no template tokens), cites its span and is written once; the memory block of the
# remote request shows each stretch once at its highest level; the raw turns and the notes are unchanged. With the remote endpoint failing, the next day's
# summary is written by the local model.
# covers: Volocal/Memory/RollupPlanner.swift Volocal/Memory/RollupJob.swift Volocal/Pipeline/NoteJob.swift Volocal/LLM/CompactionJob.swift Volocal/LLM/NoteWriters.swift
# covers: Volocal/LLM/RemoteHistoryCut.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMManager.swift Volocal/LLM/ContextAssembler.swift Volocal/Memory/MemoryBlock.swift
# covers: Volocal/Memory/TimelineMemory.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsRollup.swift Volocal/Debug/HarnessCommandsTimeline.swift
# covers: scripts/fixtures/t05-seed.py scripts/mac-llm-server.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet. Evidence -> docs/ai/evidence/T05/remote-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T05"; mkdir -p "$EV"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
SEED=scripts/fixtures/t05-seed.py
fail=0
. scripts/c01-lib.sh
c() { local n="$1"; shift; $D cmd "$@" > "$EV/remote-$n.json" 2>&1; }
ckr() { ck "$EV/remote-$1.json" "$2" "$3"; }
jr() { python3 -I - "$EV/remote-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":120}" 140; }
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer"; exit 1; }
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
$D ensure >/dev/null 2>&1
read -r WANT WANTFP _ < "$ROOT/build/c01-installed.identity" 2>/dev/null || WANT=""
[ -n "$WANT" ] && [ "$(phone_identity)" = "$WANT" ] && [ "$(scripts/review.sh fingerprint)" = "$WANTFP" ] || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c settings0 get_settings
PARSED="$(python3 -I - "$EV/remote-settings0.json" <<'PY'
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
  $D cmd rollup_clock '{}' >/dev/null 2>&1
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
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null; $D cmd rollup_clock '{}' >/dev/null
# The roll-up job keeps its records for the life of the app, not of the timeline: what this run wrote is what comes after these.
c ru00 rollup_state; J0="$(jr ru00 'len(r["jobs"])')"

# 1. `c` of the remote writer: what one real note of a real exchange passes with (the remote model has no calibration).
CALTEXT="Today I spent the whole morning walking along the river with my sister, we talked about her new job, the long train trip she is planning for the spring, and what we should cook for dinner on Sunday when our cousins come to visit."
turn w1 "$CALTEXT"
for _ in $(seq 1 18); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms00 memory_state
  [ "$(jr ms00 'r["notes"]')" -ge 1 ] 2>/dev/null && break
done
C="$(jr ms00 'max([v for v in r["noteJob"]["c"].values() if v] or [0])')"
[ "${C:-0}" -gt 0 ] || { echo "FAIL no note passed on the remote path, so no capacity c is known"; exit 1; }
echo "== remote c=$C tokens"
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null

# 2. The five weeks are seeded, their replies as answered remotely, with the unnoted day: the remote model writes its notes and every summary.
python3 -I $SEED seed "$C" remote > "$EV/remote-seed.json"
N="$(python3 -I -c "import json;print(len(json.load(open('$EV/remote-seed.json'))))")"
for i in $(seq 0 $((N-1))); do
  python3 -I -c "import json;print(json.dumps(json.load(open('$EV/remote-seed.json'))[$i]))" > "$ROOT/build/t05-seed-$i.json"
  c seed$i timeline_seed "$(cat "$ROOT/build/t05-seed-$i.json")" 300
done
c ts0 timeline_state; c ms0 memory_state
cp "$EV/remote-ms0.json" "$EV/remote-memory-before.json"; cp "$EV/remote-ts0.json" "$EV/remote-timeline-before.json"
ckr ms0 'r["notes"]>0 and r["summaries"]==0 and r["facts"]>=3' "the five weeks are seeded with their notes ($(jr ms0 'r["notes"]')) and facts, no summary yet"

# 3. The jobs run in the breaks until nothing is due.
turn k0 "Say hello in one short sentence."
DONE=0; t0=$SECONDS; I=0
while [ $((SECONDS-t0)) -lt "${T05_ROLLUP_LIMIT_S:-300}" ]; do
  c ru rollup_state '{"poke":true}'
  if [ "$(jr ru 'r["nothingDue"]')" = "true" ] && [ "$(jr ru 'r["accepted"]')" -ge 1 ] 2>/dev/null; then DONE=1; break; fi
  I=$((I+1)); turn k$I "Tell me one small thing about the number $((I+10)), in one short sentence."
  $D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1
done
ckr ru '"'"$DONE"'"=="1"' "the jobs ran until nothing is due ($(jr ru 'r["accepted"]') summaries written, rejections $(jr ru 'r["rejections"]'), failures $(jr ru 'r["failures"]'))"
ckr ru 'all(x["route"]=="remote" for x in r["jobs"][int("'"$J0"'"):] if x.get("accepted"))' "every summary was written by the remote model"
ckr ru 'all(s["model"] is not None and s["model"].startswith("remote:") for s in r["summaries"])' "and each records the remote model that wrote it"
# The remote request's memory block changes at a step (4.4: the request's prefix changes once per step, so a held block does not follow the summaries
# written after it was built): the step is taken, its notes are waited for inside the app, and the next request carries the block at its highest levels.
c cn compact_now '{"wait":300}' 340
[ "$(jr cn '"error" in r')" = "false" ] || { echo "FAIL compact_now: $(jr cn 'r.get("error")')"; exit 1; }
turn m1 "What is my name?"
c ts1 timeline_state; c ms1 memory_state; c ru2 rollup_state
cp "$EV/remote-ru2.json" "$EV/remote-rollup.json"; cp "$EV/remote-ms1.json" "$EV/remote-memory.json"; cp "$EV/remote-ts1.json" "$EV/remote-timeline-after.json"
python3 -I $SEED verify "$EV" "remote-" 2>&1 | sed "s#^#  #" | tee "$EV/remote-verify.txt"
[ "${PIPESTATUS[0]}" = 0 ] || fail=1
# Written once.
c ru3 rollup_state '{"poke":true}'; $D cmd bg_wait '{"for":"idle","timeout":60}' 80 >/dev/null 2>&1; c ru4 rollup_state
python3 -I - "$EV/remote-ru2.json" "$EV/remote-ru4.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
a,b=ld(sys.argv[1]),ld(sys.argv[2])
ok=[(s["id"],s["first"],s["last"],s["tokens"]) for s in a["summaries"]]==[(s["id"],s["first"],s["last"],s["tokens"]) for s in b["summaries"]] and a["accepted"]==b["accepted"]
print(("PASS " if ok else "FAIL ")+"a summary is written once and never rewritten (%d summaries, unchanged on a second look)"%len(b["summaries"]))
sys.exit(0 if ok else 1)
PY
ckr ms1 'r["remote"]["shown"] and max(e["level"] for e in r["remote"]["entries"])>=2' "the remote request carries a memory block with summaries (levels $(jr ms1 'sorted({e["level"] for e in r["remote"]["entries"]})'))"

# 4. The remote endpoint fails: the next day's summary is written by the local model and is still written. The local model has no shipped capacity c here, so
# one real note of a real exchange passes on it first (as for the remote model above): without a known c its writer starts at the smallest unit, one note.
$D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null
turn wl "$CALTEXT"
for _ in $(seq 1 18); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c msl memory_state
  [ "$(jr msl 'max([v for k,v in r["noteJob"]["c"].items() if v and not k.startswith("remote:")] or [0])')" -gt 0 ] 2>/dev/null && break
done
ckr msl 'max([v for k,v in r["noteJob"]["c"].items() if v and not k.startswith("remote:")] or [0])>0' "a note passed on the local model, so its capacity c is known ($(jr msl '{k:v for k,v in r["noteJob"]["c"].items() if not k.startswith("remote:")}'))"
python3 -I $SEED more remote | python3 -I -c "import json,sys;print(json.dumps(json.load(sys.stdin)))" > "$ROOT/build/t05-more.json"
$D cmd set_remote "{\"baseURL\":\"http://100.119.72.125:9/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}' >/dev/null
c more timeline_seed "$(cat "$ROOT/build/t05-more.json")" 120
BEFORE="$(jr ru4 'r["accepted"]')"; JB="$(jr ru4 'len(r["jobs"])')"
for _ in $(seq 1 12); do
  c ruf rollup_state '{"poke":true}'
  [ "$(jr ruf 'r["accepted"]')" -gt "$BEFORE" ] 2>/dev/null && break
  $D cmd bg_wait '{"for":"idle","timeout":30}' 50 >/dev/null 2>&1
done
ckr ruf 'r["accepted"]>int("'"$BEFORE"'") and any(x.get("accepted") and x["route"]=="local" and x["level"]==2 for x in r["jobs"][int("'"$JB"'"):])' "with the remote endpoint failing the day's summary was written by the local model (failures counted: $(jr ruf 'r["failures"]'))"
exit $fail
