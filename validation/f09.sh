#!/usr/bin/env bash
# F09 on-device validation (conversation-feel L3): three injected turns each enter the thinking phase with a visible
# thinking look chosen at utterance end; the look differs across consecutive turns; an acknowledgement (nod or blink)
# fired at utterance end, while the face was still listening; and the thinking face renders inside the frame budget.
# covers: Volocal/Face Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsFace.swift
# serial-audio
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${F09_EVIDENCE:-$ROOT/docs/ai/evidence/F09}"; mkdir -p "$OUT"
D=scripts/device.sh
fail=0
py() { python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() {
  local name="$1"; shift
  $D cmd "$@" > "$OUT/$name.json" 2>&1
  if grep -q '"appRunning" *: *false' "$OUT/$name.json"; then echo "FAIL $name: app process is not running (crashed); aborting"; exit 1; fi
}

CONFIG="${F09_CONFIG:-Perf}" $D deploy > "$OUT/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-mood set_mood '{"mood":"neutral"}'
c 00-state face_state '{}'
base=$(python3 -c "import json;d=json.load(open('$OUT/00-state.json'));print(d.get('result',d)['thinking']['turns'])")
prevAck=$(python3 -c "import json;d=json.load(open('$OUT/00-state.json'));print(d.get('result',d)['thinking']['ackCount'])")

i=0
for text in "What is the tallest mountain in the world?" "Please set a timer for ten minutes." "No, I meant the other one."; do
  i=$((i+1))
  c "t$i-inject" inject_transcript "{\"text\":\"$text\"}"
  c "t$i-wait" wait_turn '{"timeout":120}' 140
  c "t$i-state" face_state '{}'
  want=$((base+i)); ack=$((prevAck+i))
  py "$OUT/t$i-state.json" "r['thinking']['turns']==$want and r['thinking']['last'] is not None" "turn $i: thinking phase entered with a chosen look"
  py "$OUT/t$i-state.json" "r['thinking']['ackCount']==$ack and r['thinking']['ack'] in ('nod','blink') and r['thinking']['ackPhase']=='listening'" "turn $i: acknowledgement fired at utterance end while still listening"
  cp "$OUT/t$i-state.json" "$OUT/t$i-state.keep.json"
  python3 -c "import json;d=json.load(open('$OUT/t$i-state.json'));r=d.get('result',d);print(r['thinking']['last'],r['thinking']['form'])" > "$OUT/t$i-look.txt"
done
a=$(cut -d' ' -f1 "$OUT/t1-look.txt"); b=$(cut -d' ' -f1 "$OUT/t2-look.txt"); d3=$(cut -d' ' -f1 "$OUT/t3-look.txt")
if [ "$a" != "$b" ] && [ "$b" != "$d3" ]; then echo "PASS expression differs across consecutive turns ($a, $b, $d3)"; else echo "FAIL expression repeated across consecutive turns ($a, $b, $d3)"; fail=1; fi

# Frame budget with the thinking face on screen (held 40 s, the fps window is 8 s).
c 20-hold set_phase '{"phase":"thinking","hold":40}'
c 21-fps fps '{"seconds":8}' 60
py "$OUT/21-fps.json" 'r["renderHz"]>=55 and r["p95FrameMs"]<=20 and r["allocsPerFrame"]<=r["baselineAllocsPerFrame"]+50 and r["heapGrowthKB"]<=1024' "fps with the thinking look: >=55 Hz, p95<=20 ms, allocs<=baseline+50, no heap growth"
c 22-state face_state '{}'
py "$OUT/22-state.json" "r['phase']=='thinking' and r['thinking']['expression'] is not None and r['thinking']['weight']>0.9" "thinking phase shown with a look at full weight after the wait"
c 23-release set_phase '{"phase":"listening","hold":1}'
exit $fail
