#!/usr/bin/env bash
# D07 on-device validation: the shipped default model (the catalog's `defaultID`) is the one the app loads at launch, at its automatic
# context size, and one short spoken chat works end to end: a spoken greeting gets a spoken reply, and a spoken sum is answered through
# the `calculate` tool (the call in the model's own format, the tool row between the question and the reply, the result in the reply).
# covers: Volocal/Resources/model-catalog.json Volocal/Models/ModelCatalog.swift Volocal/Models/ModelRegistry.swift Volocal/Tools/NativeToolCalling.swift
# covers: Volocal/Tools/CalculateTool.swift Volocal/Pipeline/VoicePipeline.swift scripts/build-catalog.py scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the default model downloaded on the phone.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/D07"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
j() { python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));r=d.get('result',d);print(eval(sys.argv[2]))" "$EV/$1.json" "$2" 2>/dev/null; }
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
LISTEN=0
trap '[ $LISTEN = 1 ] && $D cmd toggle_listening >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1' EXIT

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":300}' 320
ck "$EV/00-ready.json" 'r["ready"]' "the app is ready after launch"
c 00-state state '{}'
ck "$EV/00-state.json" "r['model']['activeModelID']=='$DEF'" "the loaded model is the catalog default $DEF"
ck "$EV/00-state.json" 'r["ui"]["brain"]["loadState"]=="ready" and r["ui"]["brain"]["nCtx"]==r["ui"]["brain"]["nCtxAuto"]' "the model is ready at its automatic context size ($(j 00-state 'r["ui"]["brain"]["nCtx"]'))"
$D cmd reset_chat >/dev/null

# Two spoken turns: synthesized speech fed into the live STT path, as the mic would carry it. `segmentsBegun` counts the speech segments handed to
# playback in the current turn (reset when a turn starts), so each turn is judged by its own count after the turn.
speak() {   # name text
  scripts/make-utterance.sh "$2" --gap-ms 300 --rate 150 --out "build/utterances/d07-$1.aiff" >/dev/null
  $D put "build/utterances/d07-$1.aiff" "Documents/d07-$1.aiff" >/dev/null 2>&1
  c "$1-before" state '{}'
  c "$1-inject" inject_audio "{\"path\":\"d07-$1.aiff\"}" 60
  c "$1-wait" wait_turn '{"timeout":200}' 210
  c "$1-state" state '{}'
}
spoke() {   # name -> PASS/FAIL that the turn added a user entry and the reply was spoken
  python3 -I - "$EV/$1-before.json" "$EV/$1-state.json" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a); b=json.load(open(sys.argv[2])); b=b.get("result",b)
users=lambda s: sum(1 for m in s["pipeline"]["history"] if m["role"]=="user")
segs=b["pipeline"]["segmentsBegun"]
ok=users(b)==users(a)+1 and segs>=1
print(("PASS " if ok else "FAIL ")+"the spoken words were heard as one user turn and the reply was spoken (%d speech segment(s) this turn)"%segs); sys.exit(0 if ok else 1)
PY
}
c 01-listen toggle_listening '{}'; LISTEN=1
ck "$EV/01-listen.json" 'r=="listening"' "the pipeline is listening"
echo "== a spoken greeting gets a spoken reply"
speak hello "Hello there, how are you doing today?"
ck "$EV/hello-wait.json" 'isinstance(r,str) and len(r.split())>=1' "the turn ended with a reply: $(j hello-wait 'repr(r)[:160]')"
spoke hello

echo "== a spoken sum is answered through calculate"
speak sum "What is the square root of one hundred and forty four?"
spoke sum
c sum-tools tool_state '{}'
c sum-rows timeline_rows '{"last":8}'
ck "$EV/sum-tools.json" 'any("calculate" in s["calls"] for s in r["lastSteps"]) and r["format"] is not None' "the model called calculate in its own native format"
ck "$EV/sum-tools.json" 'any(x["name"]=="calculate" and x["kind"]=="ok" and "12" in (x["text"] or "") for s in r["lastSteps"] for x in s["results"])' "the tool result is 12"
ck "$EV/sum-wait.json" 'isinstance(r,str) and ("12" in r or "twelve" in r.lower())' "the reply carries the result: $(j sum-wait 'repr(r)[:160]')"
python3 -I - "$EV/sum-rows.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); rows=d.get("result",d)["rows"]
u=max(i for i,x in enumerate(rows) if x["role"]=="user"); seg=rows[u:]
ok=len(seg)>=3 and seg[-1]["role"]=="assistant" and all(x["role"]=="tool" for x in seg[1:-1]) and any(x.get("tool")=="calculate" for x in seg[1:-1])
print(("PASS " if ok else "FAIL ")+"the calculate step is a tool row between the question and the reply"); sys.exit(0 if ok else 1)
PY
[ $fail = 0 ] && echo "D07 PASS" || echo "D07 FAIL"
exit $fail
