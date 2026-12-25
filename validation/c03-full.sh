#!/usr/bin/env bash
# covers: Volocal/LLM/LLMBackend.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextBudget.swift Volocal/LLM/RecallBudgetReader.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/Memory/TimelineRecorder.swift Volocal/Memory/TimelineStore.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# C03 part 2 on-device check (local path), the automatic size (the override-size criteria are validation/c03.sh): the window is filled to the room
# the timed turns leave, derived from the budget (`window_fill`); the full-window read is measured and reported with the size of what it read, no prompt
# is over n less the reply reserve, and a normal turn with its prefix reused is not worse than the baseline main's build produced
# (docs/ai/evidence/C03/baseline.json: first token and first audio, plus the baseline's own spread). The read is about 36,000 tokens at the measured
# 120 tok/s (five minutes), which is why this is a part of its own.
# Time: about 570 s: deploy 22 s and setup 100 s (as c03.sh's last run measured them), about 300 s for the read (36,000 tokens at the measured
# 120 tok/s, scripts/c01-times.json), and 6 timed turns at 25 s each (scripts/c01-model.py's figure for a turn). Over 600 s is a failure: the
# fix is a faster read or fewer relaunches, never fewer criteria.
#   The baseline (docs/ai/evidence/C03/baseline.json: normal, bounded-read and lost-sequence turns) is committed evidence made once by
#   scripts/c03-baseline.sh from the pinned pre-C03 commit 4dfb9eef. This check asserts the file exists, that its `_commit` is that commit and an
#   ancestor of main, and compares a normal turn with it. The baseline's normal turns run on a near-empty chat; the check's run after the
#   full-window fill. That is the comparison the plan asks for: "a normal turn with its prefix reused is compared with the recorded baseline"
#   (context plan, C03 validation, line 1195-1196): with the prefix reused a normal turn reads only its new message, whatever the history holds.
# Evidence -> docs/ai/evidence/C03/ (files named p2-*).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
MODE=check; DROOT="$ROOT"
PIN="$(cat "$ROOT/scripts/c03-pin")"
BASE="$EV/baseline.json"
d() { (cd "$DROOT" && scripts/device.sh "$@"); }
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="p2-$1"; shift; d cmd "$@" > "$EV/$n.json" 2>&1; }
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print($2)" "$EV/p2-$1.json"; }
# Settings this run changes go back on every exit path.
restore() {
  [ -n "${CAMMODE:-}" ] && d cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}" > "$EV/p2-exit-camera.json" 2>&1
  # The Brain tab must be on screen for its reset control to exist (a relaunch closes Settings): without it the override stays on the phone and
  # every later check starts on a window too small for its terms.
  d cmd open_settings '{"tab":"brain"}' > "$EV/p2-exit-open.json" 2>&1
  d cmd ui_action '{"id":"brain.nctx.reset"}' > "$EV/p2-exit-nctx.json" 2>&1
  d cmd llm_config "{\"maxTokens\":${ORIGTOK:-160}}" > "$EV/p2-exit-tokens.json" 2>&1
  d cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":${ORIGRECALL:-true}}" > "$EV/p2-exit-recall.json" 2>&1
  d cmd mic_isolate '{"on":false}' > "$EV/p2-exit-isolate.json" 2>&1
}
loaded() {   # <tag> <nCtx or "auto">
  for _ in $(seq 1 90); do c "$1" state '{}'; python3 -I - "$EV/p2-$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
want=r["nCtxAuto"] if sys.argv[2]=="auto" else int(sys.argv[2])
sys.exit(0 if r["nCtx"]==want and r["loadState"]=="ready" else 1)
PY
  done; echo "FAIL the model never loaded at $2"; fail=1
}
# <count> exchanges of fixed wording; exchange 0 plants the dog's name.
seedbody() {   # <exchanges> <plant 0|1>: the seed_history body
  python3 -I - "$1" "$2" <<'PY'
import json,sys
n=int(sys.argv[1]); plant=sys.argv[2]=="1"; m=[]
for i in range(n):
    if i==0 and plant:
        m.append({"role":"user","text":"My dog is called Biscuit, remember that please."}); m.append({"role":"assistant","text":"[mood:happy:2] Biscuit is a lovely name for a dog, I will remember it."})
    else:
        m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
        m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
}
seed() {   # <tag> <exchanges> <plant 0|1>
  c "$1" seed_history "$(seedbody "$2" "$3")" 120
}

[ -f "$BASE" ] || { echo "FAIL no baseline at $BASE: scripts/c03-baseline.sh $PIN turns makes it"; exit 1; }
BC=$(python3 -I -c "import json,sys; print(json.load(open(sys.argv[1])).get('_commit',''))" "$BASE")
[ "$BC" = "$PIN" ] || { echo "FAIL $BASE was made at '$BC', not at the pinned commit $PIN"; exit 1; }
git merge-base --is-ancestor "$BC" main || { echo "FAIL the baseline's commit $BC is not an ancestor of main"; exit 1; }
d deploy > "$EV/p2-deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
mark() { echo "[phone $SECONDS s] $1"; }; mark deploy
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-tok llm_config '{}'; ORIGTOK=$(val 00-tok "r['maxTokens']" 2>/dev/null) || { echo "FAIL could not read the reply setting before changing it: $(head -c 300 "$EV/p2-00-tok.json")"; exit 1; }
c 00-settings get_settings '{}'; ORIGRECALL=$(val 00-settings "str(r.get('memory',{}).get('autoRecall',True)).lower()" 2>/dev/null || echo true)
trap restore EXIT
c 00-llm llm_config '{"maxTokens":48,"greedy":true}'
c 00-recall set_setting '{"key":"memory.autoRecall","value":false}'   # recall is not what this check is about

mark "before the full window"
# 2. The automatic size: fill the window, read it once, report; then a normal turn against the baseline. (The relaunch closed the Brain tab.)
c 02-open open_settings '{"tab":"brain"}'
c 02-reset ui_action '{"id":"brain.nctx.reset"}' 200
loaded 02-wait auto
# The fill is derived from the budget, not typed: `window_fill` measures the tokens one exchange of the seeded wording takes (its two messages and the
# template's framing for each) and fills the window to leave room for exactly the turns the script runs after the read. No turn is taken to learn it.
TURNS=6   # the timed turns that follow the read: three first-token turns and three first-audio turns
c 02-reset-chat2 reset_chat '{}'
c 02-fill window_fill "{\"turns\":$TURNS}" 120
NEED=$(val 02-fill "r['exchanges']"); EXCH=$(val 02-fill "r['exchangeTokens']")
echo "fill: $NEED exchanges of about $EXCH tokens each"
c 02-read timeline_turn '{"text":"What was the very first question I asked?","timeout":300}' 320
c 02-rb budget_state '{}'
c 02-rs state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
b,t,s=r("02-rb"),r("02-read"),r("02-rs")["llm"]["prefix"]
print("full-window read: %d tokens read in the first token of %.0f ms (n %d, H %d, h %d)"%(s["lastTotal"],t["firstTokenMs"],b["n"],b["H"],b["h"]))
ok=s["lastTotal"]<=b["n"]-b["R"] and 0<=b["free"]
print(("PASS " if ok else "FAIL ")+"the full window's prompt is inside n less the reply reserve")
sys.exit(0 if ok else 1)
PY
c 02-mem memory '{}'
ck "$EV/p2-02-rb.json" "r['free']>=$TURNS*$EXCH" "after the read the window has room for the $TURNS timed turns (free >= $TURNS exchanges of about $EXCH tokens)"; mark "full-window read"
c 02-n0 timeline_turn '{"text":"Say one short sentence about the number 0."}' 150
c 02-n1 timeline_turn '{"text":"Say one short sentence about the number 1."}' 150
c 02-n2 timeline_turn '{"text":"Say one short sentence about the number 2."}' 150
for i in 0 1 2; do c "02-a$i" tts_capture "{\"llm\":\"Say one short sentence about the number $i.\",\"serial\":true}" 200; done
python3 -I - "$EV" "$BASE" <<'PY' || fail=1
import json,sys
ev,base=sys.argv[1:3]; b=json.load(open(base))
def r(n): d=json.load(open(f"{ev}/p2-{n}.json")); return d.get("result",d)
ft=sorted(r(f"02-n{i}")["firstTokenMs"] for i in range(3))[1]
fa=sorted(r(f"02-a{i}")["firstAudioMs"] for i in range(3))[1]
okt=ft<=b["median"]+b["spread"]; oka=fa<=b["audioMedian"]+b["audioSpread"]
print(("PASS " if okt else "FAIL ")+f"a normal turn's first token {ft:.0f} ms against the baseline {b['median']:.0f} ms (its own spread {b['spread']:.0f} ms)")
print(("PASS " if oka else "FAIL ")+f"a normal turn's first audio {fa:.0f} ms against the baseline {b['audioMedian']:.0f} ms (its own spread {b['audioSpread']:.0f} ms)")
sys.exit(0 if okt and oka else 1)
PY
mark "end"
echo "C03 $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
