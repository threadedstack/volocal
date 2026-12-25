#!/usr/bin/env bash
# C01 (context plan 4.6): the baselines of main's build at the loaded (automatic) size of one model, on the iPhone: the app's own turns
# with the window full, timed from the end of an injected spoken utterance (first token and first audio of a normal turn, of the
# turn that reads the whole window, of the turn after it, of a lost-state turn); reading speed with the window full; footprint at the
# trigger of 4.4 on one sequence, with a second context and with a unified build; the size of the four checkpoint kinds at the full
# window and their copy and restore time at a small size; reply speed on one sequence and on the unified buffer; the stop latency of
# one prefill chunk alone and with STT running on an injected recording. The turns are repeated at one user-override size for the
# default model (any model with C01_OVERRIDE=1), so first-word delay is measured at every size the checks can produce.
# Usage: validation/c01-baseline.sh <model key>     (scripts/c01-model.py --list; one model per invocation)
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/ContextSizing.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Pipeline/VoicePipeline.swift
# covers: scripts/c01-calibration.py scripts/c01-model.py scripts/c01-lib.sh scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<key>-baseline.json (+ -engine, -turns, -turns-override);
# merged into Volocal/Resources/context-calibration.json. Estimated 8 minutes at the automatic size (+1 minute for the override size).
# Every setting the run changes (mic isolation, LLM mode, timeline saving, the model's context size, the history window, the chat) is
# put back on every path out; the timeline is not erased (saving is switched off for the run instead).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C01"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
c01_resolve "${1:-}"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
NCTX="${C01_NCTX:-4096}"
MODE0=""
restore() {
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  $D cmd timeline_saving '{"on":true}' >/dev/null 2>&1
  [ -n "$MODE0" ] && $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
  $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null 2>&1
  $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 >/dev/null 2>&1
}
trap restore EXIT

$D deploy > "$EV/$KEY-baseline-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
$D cmd get_settings > "$EV/$KEY-settings0.json" 2>&1
MODE0="$(python3 -I -c "import json;d=json.load(open('$EV/$KEY-settings0.json'));r=d.get('result',d);print(r['llm']['mode'])" 2>/dev/null)"
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd timeline_saving '{"on":false}' >/dev/null
# The spoken turns: one that reads the window and two that reuse it; and the recording the STT trials run beside.
i=0
for q in "What did we talk about most recently? Answer in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence."; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "$q" --gap-ms 300 --rate 170 --out build/utterances/c01-q$i.aiff)" --destination Documents/c01-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
  i=$((i+1))
done
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source "$(scripts/make-utterance.sh "Tell me a long story about a robot who learns to paint on a rainy afternoon, with every detail you can." --gap-ms 300 --rate 150 --out build/utterances/c01-stt.aiff)" \
  --destination Documents/c01-stt.aiff --quiet >/dev/null 2>&1 || { echo "FAIL copy the STT recording"; exit 1; }
AUD='["c01-q0.aiff","c01-q1.aiff","c01-q2.aiff"]'

# The loaded size is the automatic one: no user value for this model.
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
$D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$KEY-select.json" 2>&1
$D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD}" 540 > "$EV/$KEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns: $(head -c 300 "$EV/$KEY-turns.json")"; exit 1; }
$D cmd ctx_matrix '{"part":"engine","audio":"c01-stt.aiff"}' 540 > "$EV/$KEY-engine.json" 2>&1 || { echo "FAIL ctx_matrix engine: $(head -c 300 "$EV/$KEY-engine.json")"; exit 1; }
HAVE_OVERRIDE=0
if [ "$ROLE" = default ] || [ "${C01_OVERRIDE:-0}" = 1 ]; then
  $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$NCTX}}" >/dev/null
  $D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$KEY-select-override.json" 2>&1
  $D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD}" 300 > "$EV/$KEY-turns-override.json" 2>&1 || { echo "FAIL ctx_matrix turns (override size): $(head -c 300 "$EV/$KEY-turns-override.json")"; exit 1; }
  HAVE_OVERRIDE=1
fi
python3 -I - "$EV" "$KEY" "$HAVE_OVERRIDE" <<'PY'
import json,sys
ev,key,ov=sys.argv[1:4]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
out={"engine":ld("engine"),"turns":ld("turns")}
if ov=="1": out["turnsOverride"]=ld("turns-override")
json.dump(out,open(f"{ev}/{key}-baseline.json","w"),indent=1)
PY
B="$EV/$KEY-baseline.json"

TURN='lambda t: t["firstAudioMs"]>0 and t["firstTokenMs"]>0 and len(t["heard"])>0'
ck "$B" 'r["turns"]["nCtx"]==r["engine"]["nCtx"]' "turns and engine ran at the same loaded size ($KEY)"
ck "$B" '('"$TURN"')(r["turns"]["turns"]["turnFullRead"]) and r["turns"]["turns"]["turnFullRead"]["promptTokens"]>0.5*r["turns"]["nCtx"]' "the full-read turn (also the lost-state turn) read a window-sized prompt; first audio timed from the end of the spoken utterance"
ck "$B" 'all(('"$TURN"')(t) and t["reused"]>0.5*r["turns"]["nCtx"] for t in r["turns"]["turns"]["turnReuse"])' "normal turns at the full window (the first is the turn after the full read) reuse the state and reach first audio"
ck "$B" 'r["engine"]["readTokensPerSecondFull"]>0 and len(r["engine"]["fill"]["bands"])>=3 and r["engine"]["trigger"]["depth"]>0' "reading speed with the window full; trigger depth derived from the measured speed and exchange size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsSmall"]["kinds"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all(c.get("restoreMs") is not None and c["mb"]>0 for c in r["engine"]["checkpointsSmall"]["kinds"]) and len(r["engine"]["checkpointSizesAtFull"])==4' "four checkpoint kinds: copy and restore time at the small size, size at the full window"
ck "$B" 'r["engine"]["footprintFullSingleMB"]>0 and r["engine"]["secondContextAtFull"]["footprintMB"]>0 and r["engine"]["footprintFullUnifiedMB"]>0 and r["engine"]["buildOnUnified"]["footprintMB"]>0' "footprint at the trigger: one sequence, with a second context, with a unified build"
ck "$B" 'r["engine"]["turnAtFullWindow"]["replyTokensPerSecond"]>0 and r["engine"]["turnAtFullWindowUnified"]["replyTokensPerSecond"]>0' "reply speed on one sequence and on the unified buffer"
ck "$B" 'r["engine"]["stopAlone"]["n"]>=3 and r["engine"]["stopWithSTT"]["n"]>=3' "stop latency of one prefill chunk, alone and with STT running"
ck "$B" 'r["engine"]["sttInjection"]["error"] is None and r["engine"]["sttInjection"]["trialsInside"]>=3' "the injection ran without error and at least 3 stop trials ran inside the spoken utterance"
if [ $HAVE_OVERRIDE = 1 ]; then
  ck "$B" 'r["turnsOverride"]["nCtx"]==int("'"$NCTX"'") and ('"$TURN"')(r["turnsOverride"]["turns"]["turnFullRead"]) and all(('"$TURN"')(t) for t in r["turnsOverride"]["turns"]["turnReuse"])' "first-word delay measured at the user-override size ($NCTX)"
fi
[ $fail = 0 ] && python3 -I scripts/c01-calibration.py baseline "$KEY" "$B"
exit $fail
