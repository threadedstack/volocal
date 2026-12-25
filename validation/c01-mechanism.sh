#!/usr/bin/env bash
# C01 (context plan 4.4): which mechanism gives a background build its cells on one model, proven on the iPhone: in-place trim of
# sequence 0 with a position shift and the notes inserted, a second sequence in a unified buffer, a second context on the same
# weights, the three swap ways, seq_rm back to the system boundary, the prewarm boundary and its first-token gain, and the same
# with an image in the prompt where the catalog gives the model a projector. Runs at a small user-override size (criteria of
# mechanism, not of size), with the model's own saved context params, the microphone isolated.
# Usage: validation/c01-mechanism.sh <model key>     (scripts/c01-model.py --list; one model per invocation)
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextInitParams.swift Volocal/Vision/VisionContext.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Debug/HarnessCommandsSampling.swift
# covers: scripts/c01-calibration.py scripts/c01-model.py scripts/c01-lib.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<key>-mechanism.json; the verdict is merged into
# Volocal/Resources/context-calibration.json. Estimated 5 minutes.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C01"; mkdir -p "$EV"
D=scripts/device.sh
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
c01_resolve "${1:-}"
NCTX="${C01_NCTX:-4096}"
trap '$D cmd mic_isolate "{\"on\":false}" >/dev/null 2>&1' EXIT

$D deploy > "$EV/$KEY-mechanism-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
$D cmd mic_isolate '{"on":true}' >/dev/null
OUT="$EV/$KEY-mechanism.json"
$D cmd ctx_matrix "{\"part\":\"mechanism\",\"file\":\"$FILE\",\"nCtx\":$NCTX}" 420 > "$OUT" 2>&1 || { echo "FAIL ctx_matrix mechanism: $(head -c 300 "$OUT")"; exit 1; }

ck "$OUT" 'not any(isinstance(v,dict) and "error" in v for v in r.values())' "no probe section failed ($KEY)"
ck "$OUT" 'r["single"]["referenceTokens"]>0 and r["segments"]["rebuilt"]>0' "reference reply produced from the rebuilt prompt"
ck "$OUT" 'isinstance(r["inPlace"].get("removeAccepted"),bool) and isinstance(r["systemTrim"].get("accepted"),bool)' "in-place trim and the system-boundary trim each accepted or refused, recorded"
ck "$OUT" 'not r["inPlace"].get("shiftAccepted") or (r["inPlace"]["positionsAsFreshPrompt"] and "replyIdentical" in r["inPlace"])' "an accepted trim and shift leave the positions of a fresh prompt; the reply comparison is recorded"
ck "$OUT" 'r["sharedCells"]["turnReuseKept"] and r["sharedCells"]["buildTokens"]==r["segments"]["rebuilt"]' "unified buffer: the build took its cells beside sequence 0 and a turn after it kept its reuse"
ck "$OUT" 'r["secondContext"]["createdMB"]>=0 and "stateSetMs" in r["secondContext"]' "second context: memory and state copy into sequence 0 measured"
ck "$OUT" 'r["prewarmBoundary"]["boundaryTokens"]>0 and r["prewarm"]["firstTokenWithPrewarmMs"]["n"]>=3' "prewarm boundary found and first token measured with and without it"
ck "$OUT" 'r["verdict"]["proven"] and r["verdict"]["swapWay"] is not None' "a mechanism and a swap way are proven ($KEY: $(python3 -I -c "import json;d=json.load(open('$OUT'));r=d.get('result',d);print(r['verdict']['mechanismLabel'],'/ swap',r['verdict']['swapLabel'])" 2>/dev/null))"
if [ "$KIND" = vision ]; then
  ck "$OUT" 'r["vision"]["status"]=="measured" and r["vision"]["imageEncodeMs"]>=0 and r["vision"]["turnReuseKept"] and all(w["verified"] for w in r["vision"]["swaps"] if w["way"]==r["verdict"]["swapWay"])' "vision context: image encode time, a job beside the conversation keeps turn reuse, the chosen swap way verified with an image"
else
  ck "$OUT" 'r["vision"]["status"]=="notApplicable"' "the catalog gives this model no projector: vision not applicable"
fi
[ $fail = 0 ] && python3 -I scripts/c01-calibration.py mechanism "$KEY" "$OUT"
exit $fail
