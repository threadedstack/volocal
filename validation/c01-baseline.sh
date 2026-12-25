#!/usr/bin/env bash
# C01 (context plan 4.6): the baselines of main's build at the loaded (automatic) size of one model, on the iPhone: reading speed with
# the window full, size and copy/restore time of the four checkpoint kinds at a full window, footprint at full size on one sequence,
# with a second context and with a unified build, reply speed on one sequence and on the unified buffer, the stop latency of one
# prefill chunk alone and with STT running on an injected recording, and the app's own turns (first token and first audio of a normal
# turn at a full window, of the turn that reads the whole window, of a turn that has lost its state).
# Usage: validation/c01-baseline.sh <qwen35|gemma3|llama|lfm2>      (one model per invocation; default qwen35)
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/ContextSizing.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsModels.swift
# covers: scripts/c01-calibration.py scripts/make-utterance.sh scripts/dev-models.json
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<model>-baseline.json (+ -engine.json, -turns.json);
# merged into Volocal/Resources/context-calibration.json. Estimated 8 minutes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C01"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
KEY="${1:-qwen35}"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
case "$KEY" in
  qwen35) FILE="$DEF";                            DEVNAME="" ;;
  gemma3) FILE=gemma-3-1b-it-Q4_K_M.gguf;         DEVNAME=gemma3-1b ;;
  llama)  FILE=Llama-3.2-1B-Instruct-Q4_K_M.gguf; DEVNAME=llama32-1b ;;
  lfm2)   FILE=LFM2.5-1.2B-Instruct-Q4_K_M.gguf;  DEVNAME=lfm25-1.2b ;;
  *) echo "usage: $0 <qwen35|gemma3|llama|lfm2>"; exit 2 ;;
esac
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
restore() { $D cmd reset_chat >/dev/null 2>&1; $D cmd select_model "{\"id\":\"$DEF\"}" 300 >/dev/null 2>&1; }
trap restore EXIT

$D deploy > "$EV/$KEY-baseline-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
if [ -n "$DEVNAME" ]; then
  $D cmd list_dev_models > "$EV/$KEY-dev.json" 2>&1
  grep -q "$FILE" "$EV/$KEY-dev.json" || scripts/fetch-dev-models.sh "$DEVNAME" > "$EV/$KEY-fetch.txt" 2>&1
fi
# The loaded size is the automatic one: no user value for this model.
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
$D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$KEY-select.json" 2>&1
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd timeline_erase '{}' >/dev/null 2>&1
# The injected recording the STT trials run beside.
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source "$(scripts/make-utterance.sh "Tell me a long story about a robot who learns to paint on a rainy afternoon, with every detail you can." --gap-ms 300 --rate 150 --out build/utterances/c01-stt.aiff)" \
  --destination Documents/c01-stt.aiff --quiet >/dev/null 2>&1 || { echo "FAIL copy the STT recording"; fail=1; }

# Phase 1: the app's own turns at the loaded size (the model is loaded in the app).
$D cmd ctx_matrix '{"part":"turns","reuseTurns":3}' 540 > "$EV/$KEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns: $(head -c 300 "$EV/$KEY-turns.json")"; exit 1; }
# Phase 2: the probe engine with the app's LLM parked, at the same size.
$D cmd ctx_matrix '{"part":"engine","audio":"c01-stt.aiff"}' 540 > "$EV/$KEY-engine.json" 2>&1 || { echo "FAIL ctx_matrix engine: $(head -c 300 "$EV/$KEY-engine.json")"; exit 1; }
python3 -I - "$EV" "$KEY" <<'PY'
import json,sys
ev,key=sys.argv[1:3]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
json.dump({"engine":ld("engine"),"turns":ld("turns")},open(f"{ev}/{key}-baseline.json","w"),indent=1)
PY
B="$EV/$KEY-baseline.json"

ck "$B" 'r["turns"]["nCtx"]==r["engine"]["nCtx"]' "turns and engine ran at the same loaded size ($KEY)"
ck "$B" 'r["turns"]["turns"]["turnFullRead"]["promptTokens"]>0.5*r["turns"]["nCtx"] and r["turns"]["turns"]["turnFullRead"]["firstAudioMs"]>0' "the full-read turn read a window-sized prompt and reached first audio"
ck "$B" 'all(t["reused"]>0.5*r["turns"]["nCtx"] and t["firstAudioMs"]>0 for t in r["turns"]["turns"]["turnReuse"])' "normal turns at the full window reuse the state and reach first audio"
ck "$B" 'r["turns"]["turns"]["turnLostState"]["reused"]==0 and r["turns"]["turns"]["turnLostState"]["firstAudioMs"]>0' "the lost-state turn read the window again and reached first audio"
ck "$B" 'r["engine"]["readTokensPerSecondFull"]>0 and len(r["engine"]["fill"]["bands"])>=3' "reading speed measured with the window full"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpoints"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all(c.get("restoreMs") is not None and c["mb"]>0 for c in r["engine"]["checkpoints"])' "four checkpoint kinds: size, copy and restore time at the full window"
ck "$B" 'r["engine"]["footprintFullSingleMB"]>0 and r["engine"]["secondContextAtFull"]["footprintMB"]>0 and r["engine"]["footprintFullUnifiedMB"]>0 and r["engine"]["buildOnUnified"]["footprintMB"]>0' "footprint at the full size: one sequence, with a second context, with a unified build"
ck "$B" 'r["engine"]["turnAtFullWindow"]["replyTokensPerSecond"]>0 and r["engine"]["turnAtFullWindowUnified"]["replyTokensPerSecond"]>0' "reply speed on one sequence and on the unified buffer"
ck "$B" 'r["engine"]["stopAlone"]["n"]>=3 and r["engine"]["stopWithSTT"]["n"]>=3' "stop latency of one prefill chunk, alone and with STT running"
[ $fail = 0 ] && python3 -I scripts/c01-calibration.py baseline "$KEY" "$B"
exit $fail
