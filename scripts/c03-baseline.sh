#!/usr/bin/env bash
# Produces the C03 baselines: main's bytes and timings from the pinned commit BEFORE C03 part 1, as committed evidence.
#   scripts/c03-baseline.sh <commit> [prompts|turns|both]
# <commit> must be the commit in scripts/c03-pin (4dfb9eef), the last commit before C03 part 1: it has no
# Volocal/LLM/ContextBudget.swift. The script refuses any other commit that has that file (current main has it) and any commit that is not an
# ancestor of main. It builds the commit in a temporary git worktree (removed on exit), installs and drives it on the phone with the harness
# commands that commit has, and writes
#   prompts -> validation/c03-prompt-baseline.json   {short, tools: {chars, sha256}, _commit}   (`short`: two seeded exchanges at the automatic size and
#                                                     one fixed question; `tools`: `tool_pass`; camera, rules and mood prefill off, reply setting 48)
#   turns   -> docs/ai/evidence/C03/baseline.json    {normal, boundedRead, lostSequence first-token and first-audio timings, _commit}
# Each half takes the phone lock (owner build-c03b, FIFO) only while it runs on the phone and releases it after; the build runs before the lock.
# The phone keeps the old build afterwards; it is never uninstalled. Not a check: it lives in scripts/, outside checks.py.
set -uo pipefail
LANE="$(cd "$(dirname "$0")/.." && pwd)"; cd "$LANE"
PIN="$(cat "$LANE/scripts/c03-pin")"   # the one place the pinned commit is written
COMMIT="$(git rev-parse "${1:?commit}^{commit}")"; HALF="${2:-both}"
[ "$COMMIT" = "$PIN" ] || { echo "FAIL the baseline is made at the pinned commit $PIN, not $COMMIT"; exit 1; }
git merge-base --is-ancestor "$COMMIT" main || { echo "FAIL $COMMIT is not an ancestor of main"; exit 1; }
git cat-file -e "$COMMIT:Volocal/LLM/ContextBudget.swift" 2>/dev/null && { echo "FAIL $COMMIT already has the C03 code"; exit 1; }
OWNER=build-c03b; export VOLOCAL_LOCK_OWNER=$OWNER
EV="$LANE/docs/ai/evidence/C03/baseline"; mkdir -p "$EV"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/c03base.XXXXXX")"; WT="$TMP/wt"
cleanup() {
  scripts/device-lock.sh release $OWNER >/dev/null 2>&1 || true
  git -C "$LANE" worktree remove --force "${WT:?}" 2>/dev/null || true; git -C "$LANE" worktree prune
  rm -rf "${TMP:?}"
}
trap cleanup EXIT
git -C "$LANE" worktree add -q --detach "$WT" "$COMMIT"
if [ -d "$LANE/build/DerivedData/SourcePackages" ]; then mkdir -p "$WT/build/DerivedData" && cp -cR "$LANE/build/DerivedData/SourcePackages" "$WT/build/DerivedData/"; fi
d() { (cd "$WT" && scripts/device.sh "$@"); }
c() { local n="$1"; shift; d cmd "$@" > "$EV/$n.json" 2>&1; }
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print($2)" "$EV/$1.json"; }
echo "building $COMMIT"; d build > "$EV/build.log" 2>&1 || { echo "FAIL build"; exit 1; }
seed() {   # <name> <exchanges>
  local body; body=$(python3 -I - "$2" <<'PY'
import json,sys
m=[]
for i in range(int(sys.argv[1])):
    m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
    m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
)
  c "$1" seed_history "$body" 120
}
phone() {   # <half>: take the phone, deploy, set up, run, put settings back, release
  scripts/device-lock.sh acquire $OWNER 7200 || { echo "FAIL no phone lock"; return 1; }
  local started=$SECONDS
  d deploy > "$EV/$1-deploy.log" 2>&1 || { echo "FAIL deploy"; return 1; }
  c "$1-ready" wait_ready '{"timeout":240}' 260
  c "$1-isolate" mic_isolate '{"on":true}'
  c "$1-mode" set_llm_mode '{"mode":"localOnly"}'
  c "$1-erase" timeline_erase '{}'
  c "$1-tok0" llm_config '{}'; local tok; tok=$(val "$1-tok0" "r['maxTokens']")
  c "$1-st" state '{}'
  local cam prefill
  cam=$(val "$1-st" "r['settings']['camera']['mode']"); prefill=$(val "$1-st" "str(r['settings']['debug']['moodPrefill']).lower()")
  c "$1-llm" llm_config '{"maxTokens":48}'
  c "$1-prefill" set_setting '{"key":"debug.moodPrefill","value":false}'
  c "$1-camoff" set_setting '{"key":"camera.mode","value":"off"}'
  local rc=0
  case "$1" in prompts) run_prompts || rc=1 ;; turns) run_turns || rc=1 ;; esac
  c "$1-x-cam" set_setting "{\"key\":\"camera.mode\",\"value\":\"$cam\"}"
  c "$1-x-prefill" set_setting "{\"key\":\"debug.moodPrefill\",\"value\":$prefill}"
  c "$1-x-tok" llm_config "{\"maxTokens\":$tok}"
  c "$1-x-reuse" llm_prefix_reuse '{"enabled":true}'
  c "$1-x-isolate" mic_isolate '{"on":false}'
  echo "phone seconds ($1): $((SECONDS - started))"
  scripts/device-lock.sh release $OWNER >/dev/null 2>&1 || true
  return $rc
}
run_prompts() {
  seed p-seed 2
  c p-turn timeline_turn '{"text":"What was the very first question I asked?","until":"firstToken"}' 90
  c p-short last_prompt '{}'
  c p-stop reset_chat '{}'
  c p-tools tool_pass '{"text":"What do you see right now?","tools":["look"],"maxTokens":1,"greedy":true}' 90
  python3 -I - "$EV" "$LANE/validation/c03-prompt-baseline.json" "$COMMIT" <<'PY'
import json,sys,hashlib
ev,out,commit=sys.argv[1:4]
def p(n):
    d=json.load(open(f"{ev}/{n}.json")); r=d.get("result",d); return r.get("lastPrompt") or r["prompt"]
res={"_commit":commit}
for case,f in (("short","p-short"),("tools","p-tools")):
    t=p(f); res[case]={"sha256":hashlib.sha256(t.encode()).hexdigest(),"chars":len(t)}
json.dump(res,open(out,"w"),indent=1,sort_keys=True); print(res)
PY
}
run_turns() {
  # Three kinds of turn at the loaded size: a normal turn (prefix reused), a bounded read (the history was replaced, so the cut prompt is read
  # from the system block) and a lost sequence (prefix reuse off: nothing is reused). The pinned build cannot hold a full window, so these
  # are its rows of each kind.
  c t-reset reset_chat '{}'
  for i in 0 1 2; do c "t-n$i" timeline_turn "{\"text\":\"Say one short sentence about the number $i.\"}" 90; done
  for i in 0 1 2; do c "t-a$i" tts_capture "{\"llm\":\"Say one short sentence about the number $i.\",\"serial\":true}" 150; done
  # 30 exchanges (60 messages): the pinned build keeps at most 80 entries, so a larger seed leaves the history length unchanged and its
  # timeline_turn never sees the reply arrive.
  seed t-seed 30
  c t-b timeline_turn '{"text":"Say one short sentence about the number 9."}' 90
  c t-ba tts_capture '{"llm":"Say one short sentence about the number 10.","serial":true}' 150
  c t-off llm_prefix_reuse '{"enabled":false}'
  c t-l timeline_turn '{"text":"Say one short sentence about the number 11."}' 90
  c t-la tts_capture '{"llm":"Say one short sentence about the number 12.","serial":true}' 150
  python3 -I - "$EV" "$LANE/docs/ai/evidence/C03/baseline.json" "$COMMIT" <<'PY'
import json,sys
ev,out,commit=sys.argv[1:4]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
ft=[r(f"t-n{i}")["firstTokenMs"] for i in range(3)]; fa=[r(f"t-a{i}")["firstAudioMs"] for i in range(3)]
med=lambda v: sorted(v)[1]
res={"_commit":commit,"build":"pre-C03","median":med(ft),"spread":max(ft)-min(ft),"audioMedian":med(fa),"audioSpread":max(fa)-min(fa),"firstTokenMs":ft,"firstAudioMs":fa,
     "boundedRead":{"firstTokenMs":r("t-b")["firstTokenMs"],"firstAudioMs":r("t-ba")["firstAudioMs"]},
     "lostSequence":{"firstTokenMs":r("t-l")["firstTokenMs"],"firstAudioMs":r("t-la")["firstAudioMs"]}}
json.dump(res,open(out,"w"),indent=1,sort_keys=True); print(res)
PY
}
rc=0
[ "$HALF" = both ] || [ "$HALF" = prompts ] && { phone prompts || rc=1; }
[ "$HALF" = both ] || [ "$HALF" = turns ] && { phone turns || rc=1; }
exit $rc
