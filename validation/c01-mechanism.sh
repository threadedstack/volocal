#!/usr/bin/env bash
# C01 (context plan 4.4): which mechanism gives a background build its cells on one model, proven on the iPhone: in-place trim of
# sequence 0 with a position shift and the notes inserted, a second sequence in a unified buffer, a second context on the same
# weights, the three swap ways, seq_rm back to the system boundary, the prewarm boundary and its first-token gain, and the same
# with an image in the prompt where the model has a projector. Runs at a small user-override size (criteria of mechanism, not of size).
# Usage: validation/c01-mechanism.sh <qwen35|gemma3|llama|lfm2>     (one model per invocation; default qwen35)
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextInitParams.swift Volocal/Vision/VisionContext.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Debug/HarnessCommandsSampling.swift
# covers: scripts/c01-calibration.py scripts/dev-models.json
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<model>-mechanism.json; the verdict is merged into
# Volocal/Resources/context-calibration.json. Estimated 5 minutes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C01"; mkdir -p "$EV"
D=scripts/device.sh
export CONFIG="${CONFIG:-Perf}"
KEY="${1:-qwen35}"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
case "$KEY" in
  qwen35) PATHARG=default;                                   FILE="$DEF";                              DEVNAME="" ;;
  gemma3) PATHARG=dev/gemma-3-1b-it-Q4_K_M.gguf;             FILE=gemma-3-1b-it-Q4_K_M.gguf;           DEVNAME=gemma3-1b ;;
  llama)  PATHARG=dev/Llama-3.2-1B-Instruct-Q4_K_M.gguf;     FILE=Llama-3.2-1B-Instruct-Q4_K_M.gguf;   DEVNAME=llama32-1b ;;
  lfm2)   PATHARG=dev/LFM2.5-1.2B-Instruct-Q4_K_M.gguf;      FILE=LFM2.5-1.2B-Instruct-Q4_K_M.gguf;    DEVNAME=lfm25-1.2b ;;
  *) echo "usage: $0 <qwen35|gemma3|llama|lfm2>"; exit 2 ;;
esac
NCTX="${C01_NCTX:-4096}"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}

$D deploy > "$EV/$KEY-mechanism-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
if [ -n "$DEVNAME" ]; then
  $D cmd list_dev_models > "$EV/$KEY-dev.json" 2>&1
  grep -q "$FILE" "$EV/$KEY-dev.json" || scripts/fetch-dev-models.sh "$DEVNAME" > "$EV/$KEY-fetch.txt" 2>&1
fi
OUT="$EV/$KEY-mechanism.json"
$D cmd ctx_matrix "{\"part\":\"mechanism\",\"model\":\"$PATHARG\",\"nCtx\":$NCTX}" 420 > "$OUT" 2>&1 || { echo "FAIL ctx_matrix mechanism: $(head -c 300 "$OUT")"; exit 1; }

ck "$OUT" 'not any(isinstance(v,dict) and "error" in v for v in r.values())' "no probe section failed ($KEY)"
ck "$OUT" 'r["single"]["referenceTokens"]>0 and r["segments"]["rebuilt"]>0' "reference reply produced from the rebuilt prompt"
ck "$OUT" 'isinstance(r["inPlace"].get("removeAccepted"),bool) and isinstance(r["systemTrim"].get("accepted"),bool)' "in-place trim and the system-boundary trim each accepted or refused, recorded"
ck "$OUT" 'r["inPlace"]["removeAccepted"] is False or r["inPlace"].get("shiftAccepted") is False or "replyIdentical" in r["inPlace"]' "an accepted trim reports whether the reply equals a fresh prefill"
ck "$OUT" 'r["sharedCells"]["turnReuseKept"] and r["sharedCells"]["buildTokens"]==r["segments"]["rebuilt"]' "unified buffer: the build took its cells beside sequence 0 and a turn after it kept its reuse"
ck "$OUT" 'r["secondContext"]["createdMB"]>=0 and "stateSetMs" in r["secondContext"]' "second context: memory and state copy into sequence 0 measured"
ck "$OUT" 'r["prewarmBoundary"]["boundaryTokens"]>0 and r["prewarm"]["firstTokenWithPrewarmMs"]["n"]>=3' "prewarm boundary found and first token measured with and without it"
ck "$OUT" 'r["verdict"]["proven"] and r["verdict"]["swapWay"] is not None' "a mechanism and a swap way are proven ($KEY: mechanism $(python3 -I -c "import json;d=json.load(open('$OUT'));r=d.get('result',d);print(r['verdict']['mechanismLabel'],'/ swap',r['verdict']['swapLabel'])"))"
if [ "$KEY" = qwen35 ]; then
  ck "$OUT" 'r["vision"]["status"]=="measured" and r["vision"]["imageEncodeMs"]>=0 and r["vision"]["turnReuseKept"] and all(w["verified"] for w in r["vision"]["swaps"] if w["way"]==r["verdict"]["swapWay"])' "vision context: image encode time, a job beside the conversation keeps turn reuse, the chosen swap way verified with an image"
else
  ck "$OUT" 'r["vision"]["status"]=="notApplicable"' "no projector for this model: vision not applicable"
fi
[ $fail = 0 ] && python3 -I scripts/c01-calibration.py mechanism "$KEY" "$OUT"
exit $fail
