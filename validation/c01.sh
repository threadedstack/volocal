#!/usr/bin/env bash
# C01 (context plan 4.4, 4.6): for one model, on the iPhone, the proof of which mechanism gives a background build its cells and
# the baselines of main's build.
#   Mechanism (at a small user-override size, with the model's own saved context params, mic isolated): in-place trim of sequence 0 with
#   a position shift and the notes inserted; a second sequence in a unified buffer; a second context on the same weights; the three swap
#   ways; seq_rm back to the system boundary; the prewarm boundary and its first-token gain; the same with an image where the catalog
#   gives the model a projector.
#   Baseline (at the loaded automatic size): the app's own turns with the window full, timed from the end of an injected spoken
#   utterance (the turn that reads the window, which is also the lost-state turn on this build, and the turns after it); reading speed
#   with the window full; footprint at the trigger of 4.4 on one sequence, with a second context and with a unified build; the four
#   checkpoint kinds (size, copy and restore time at the full window where they fit, at a small size always); reply speed on one sequence
#   and on the unified buffer; the stop latency of one prefill chunk alone and with STT running on an injected recording. The turns are
#   repeated at one user-override size for the default model (any model with C01_OVERRIDE=1).
# Mechanism and baseline share ONE load of the weights (the app's LLM parked once) and one deploy: the app is deployed only when the
# build on the phone is not this lane's current one.
# Usage: validation/c01.sh <model key>     (scripts/c01-model.py --list; one model per invocation; validate-changed runs one check per key)
#   `<default key>+override` is the default model's turns at the user-override size, its own invocation.
# Mechanism and baseline share ONE load of the weights (the app's LLM parked once, not loaded again afterwards). The app is installed
# only when the executable on the phone is not the one just built (the harness reads the installed build's SHA-256).
# Time, step by step, at the measured speed of the default model (400 tok/s read, n = 36,864; 1B and 2.6B models scale by parameters):
#   default model, full key:  build + identity check 0.5 min; select 0.25; recordings 0.3; the turn that reads the window
#     (36,600 tokens / 400) 1.5 + 3 reuse turns x 0.3 = 0.9; probe: weights 0.1, mechanism at 2,048 cells with the image 1.1, small
#     checkpoints 0.2, single context filled to the trigger depth (about 28,000 / 400) 1.2, full-window checkpoint copies 0.1, second
#     context build 0.3, unified restore 0.05 + build 0.3 + stop trials 0.3; select default 0.25  = about 7.6 min.
#   default model, `+override` key: 0.5 + 0.25 + 0.3 + a 4,096-cell window read 0.2 + 3 turns 0.9 + select 0.25 = about 2.5 min.
#   other models (2 reuse turns, no vision, no override): the same steps with their own n and speed, from the catalog geometry and
#     ContextSizing (approximate): qwen3.5-2b-q4_k_m 6.5 min, qwen3-1.7b 4 (n = 11.8k), gemma-3-1b 5.5, llama-3.2-1b 6.5 (n = 50k),
#     llama-3.2-3b 3 (n = 3.8k), lfm2.5-2.6b 9.5 (n = 48k at about 280 tok/s: the two window reads take 4.5 min): this one is the
#     tightest. Total for the seven keys and the override key: about 45 minutes.
# per-model: python3 scripts/c01-model.py --list
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextInitParams.swift Volocal/LLM/ContextSizing.swift Volocal/LLM/LocalLlamaProvider.swift
# covers: Volocal/Vision/VisionContext.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Debug/HarnessCommandsSampling.swift Volocal/Debug/HarnessCommandsTimeline.swift
# covers: scripts/c01-calibration.py scripts/c01-model.py scripts/c01-lib.sh scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<key>.json (+ -turns, -turns-override, -probe); merged into
# Volocal/Resources/context-calibration.json. Estimated 8 minutes (7 to 8 for a 1B model). Every setting the run changes (mic isolation,
# LLM mode, timeline saving, the model's context size, the history window, the chat) is put back, to the value it had, on every path out.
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
NCTX="${C01_NCTX:-4096}"          # the user-override size of the override key
MECH="${C01_MECH_NCTX:-2048}"     # the small size the mechanism probes run at (they prove criteria of mechanism, not of size)
MODE0=""; SAVING0=""; CTX0="null"; SAVED=0; LOADED=""
restore() {
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ $SAVED = 1 ]; then
    [ -n "$SAVING0" ] && $D cmd timeline_saving "{\"on\":$SAVING0}" >/dev/null 2>&1
    [ -n "$MODE0" ] && $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":$CTX0}" >/dev/null 2>&1
  fi
  # Not forced: nothing is loaded after the probe, so this loads the default; when the default is already loaded it does nothing.
  $D cmd select_model "{\"id\":\"$DEF\"}" 300 >/dev/null 2>&1
}
trap restore EXIT

# The app is installed only when the executable on the phone differs from the one just built.
$D build > "$EV/$BASEKEY-build.log" 2>&1 || { echo "FAIL build"; exit 1; }
LOCAL="$(shasum -a 256 "$ROOT/build/DerivedData/Build/Products/$CONFIG-iphoneos/Volocal.app/Volocal" | cut -d' ' -f1)"
PHONE=""
if $D ensure >/dev/null 2>&1; then
  PHONE="$($D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null)"
fi
if [ -n "$PHONE" ] && [ "$PHONE" = "$LOCAL" ]; then echo "install skipped: the phone runs the build just made ($CONFIG)"
else $D deploy > "$EV/$BASEKEY-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }; fi
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
$D cmd get_settings > "$EV/$BASEKEY-settings0.json" 2>&1
$D cmd timeline_saving '{}' > "$EV/$BASEKEY-saving0.json" 2>&1
PARSED="$(python3 -I - "$EV/$BASEKEY-settings0.json" "$EV/$BASEKEY-saving0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,f=s(sys.argv[1]),s(sys.argv[2]),sys.argv[3]
mode=st["llm"]["mode"]; saving=sv["saving"]
assert isinstance(mode,str) and isinstance(saving,bool)
print("MODE0=%s SAVING0=%s CTX0=%s SAVED=1" % (mode, "true" if saving else "false", "'"+json.dumps(st.get("ctxByModelID",{}).get(f))+"'"))
PY
)" || { echo "FAIL cannot read the settings to put back (get_settings / timeline_saving): nothing was changed"; exit 1; }
eval "$PARSED"
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd timeline_saving '{"on":false}' >/dev/null
# The spoken turns (one that reads the window, then the turns that reuse it: 3 on the default model, 2 on the others) and the recording
# the STT trials run beside.
NTURNS=3; [ "$ROLE" = default ] && NTURNS=4      # the full-read turn + 2 reuse turns (3 on the default model)
Q=("What did we talk about most recently? Answer in one short sentence." "Tell me one small thing about the number two, in one short sentence."
   "And one more small thing about the number three, in one short sentence." "Last one: a small thing about the number four, in one short sentence.")
AUD="["
for ((i=0; i<NTURNS; i++)); do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c01-q$i.aiff)" --destination Documents/c01-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
  AUD="$AUD\"c01-q$i.aiff\","
done
AUD="${AUD%,}]"
# The recording the STT trials run beside: about 5 s of speech, as long as a dozen stop trials need.
if [ "$PART" != override ]; then
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "Tell me a long story about a robot who learns to paint, please." --gap-ms 300 --rate 150 --out build/utterances/c01-stt.aiff)" \
    --destination Documents/c01-stt.aiff --quiet >/dev/null 2>&1 || { echo "FAIL copy the STT recording"; exit 1; }
fi

if [ "$PART" = override ]; then
  # The default model's turns at the user-override size: its own invocation.
  $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$NCTX}}" >/dev/null
  $D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$BASEKEY-select-override.json" 2>&1
  $D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD}" 300 > "$EV/$BASEKEY-turns-override.json" 2>&1 || { echo "FAIL ctx_matrix turns (override size): $(head -c 300 "$EV/$BASEKEY-turns-override.json")"; exit 1; }
  python3 -I - "$EV" "$BASEKEY" <<'PY'
import json,sys
ev,key=sys.argv[1:3]
d=json.load(open(f"{ev}/{key}-turns-override.json")); json.dump({"turnsOverride":d.get("result",d)},open(f"{ev}/{key}-override.json","w"),indent=1)
PY
  O="$EV/$BASEKEY-override.json"
  echo "== first-word delay at the user-override size ($BASEKEY, n=$NCTX)"
  TURN='lambda t: t["firstAudioMs"]>0 and t["firstTokenMs"]>0 and len(t["heard"])>0'
  ck "$O" 'r["turnsOverride"]["nCtx"]==int("'"$NCTX"'") and ('"$TURN"')(r["turnsOverride"]["turns"]["turnFullRead"]) and all(('"$TURN"')(t) for t in r["turnsOverride"]["turns"]["turnReuse"])' "turns at the user-override size: first token and first audio from the end of the spoken utterance"
  [ $fail = 0 ] && python3 -I scripts/c01-calibration.py override "$BASEKEY" "$O"
  exit $fail
fi
# The loaded size is the automatic one: no user value for this model.
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
$D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$BASEKEY-select.json" 2>&1
$D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD}" 540 > "$EV/$BASEKEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns: $(head -c 300 "$EV/$BASEKEY-turns.json")"; exit 1; }
$D cmd ctx_matrix "{\"part\":\"probe\",\"file\":\"$FILE\",\"nCtx\":$MECH,\"audio\":\"c01-stt.aiff\"}" 540 > "$EV/$BASEKEY-probe.json" 2>&1 || { echo "FAIL ctx_matrix probe: $(head -c 300 "$EV/$BASEKEY-probe.json")"; exit 1; }
python3 -I - "$EV" "$BASEKEY" <<'PY'
import json,sys
ev,key=sys.argv[1:3]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
p=ld("probe")
out={"mechanism":p["mechanism"],"engine":p["engine"],"turns":ld("turns")}
json.dump(out,open(f"{ev}/{key}.json","w"),indent=1)
json.dump(p["mechanism"],open(f"{ev}/{key}-mechanism.json","w"),indent=1)
json.dump({"engine":out["engine"],"turns":out["turns"]},open(f"{ev}/{key}-baseline.json","w"),indent=1)
PY
M="$EV/$BASEKEY-mechanism.json"; B="$EV/$BASEKEY-baseline.json"

echo "== mechanism ($BASEKEY, n=$MECH)"
ck "$M" 'not any(isinstance(v,dict) and "error" in v for v in r.values())' "no probe section failed"
ck "$M" 'r["single"]["referenceTokens"]>0 and r["segments"]["rebuilt"]>0' "reference reply produced from the rebuilt prompt"
ck "$M" 'isinstance(r["inPlace"].get("removeAccepted"),bool) and isinstance(r["systemTrim"].get("accepted"),bool)' "in-place trim and the system-boundary trim each accepted or refused, recorded"
ck "$M" 'not r["inPlace"].get("shiftAccepted") or (r["inPlace"]["positionsAsFreshPrompt"] and "replyIdentical" in r["inPlace"])' "an accepted trim and shift leave the positions of a fresh prompt; the reply comparison is recorded"
ck "$M" 'r["sharedCells"]["turnReuseKept"] and r["sharedCells"]["buildTokens"]==r["segments"]["rebuilt"]' "unified buffer: the build took its cells beside sequence 0 and a turn after it kept its reuse"
ck "$M" 'r["secondContext"]["createdMB"]>=0 and "stateSetMs" in r["secondContext"]' "second context: memory and state copy into sequence 0 measured"
ck "$M" 'r["prewarmBoundary"]["boundaryTokens"]>0 and r["prewarm"]["firstTokenWithPrewarmMs"]["n"]>=3' "prewarm boundary found and first token measured with and without it"
ck "$M" 'r["verdict"]["proven"] and r["verdict"]["swapWay"] is not None' "a mechanism and a swap way are proven: $(python3 -I -c "import json;r=json.load(open('$M'));print(r['verdict']['mechanismLabel'],'/ swap',r['verdict']['swapLabel'])" 2>/dev/null)"
if [ "$KIND" = vision ]; then
  ck "$M" 'r["vision"]["status"]=="measured" and r["vision"]["imageEncodeMs"]>=0 and r["vision"]["turnReuseKept"] and all(w["verified"] for w in r["vision"]["swaps"] if w["way"]==r["verdict"]["swapWay"])' "vision context: image encode time, a job beside the conversation keeps turn reuse, the chosen swap way verified with an image"
else
  ck "$M" 'r["vision"]["status"]=="notApplicable"' "the catalog gives this model no projector: vision not applicable"
fi
echo "== baseline ($BASEKEY, automatic size)"
TURN='lambda t: t["firstAudioMs"]>0 and t["firstTokenMs"]>0 and len(t["heard"])>0'
ck "$B" 'r["turns"]["nCtx"]==r["engine"]["nCtx"]' "turns and engine ran at the same loaded size"
ck "$B" '('"$TURN"')(r["turns"]["turns"]["turnFullRead"]) and r["turns"]["turns"]["turnFullRead"]["promptTokens"]>0.5*r["turns"]["nCtx"]' "the full-read turn (also the lost-state turn) read a window-sized prompt; first audio timed from the end of the spoken utterance"
ck "$B" 'all(('"$TURN"')(t) and t["reused"]>0.5*r["turns"]["nCtx"] for t in r["turns"]["turns"]["turnReuse"])' "normal turns at the full window (the first is the turn after the full read) reuse the state and reach first audio"
ck "$B" 'r["engine"]["readTokensPerSecondFull"]>0 and len(r["engine"]["fill"]["bands"])>=3 and r["engine"]["trigger"]["depth"]>0' "reading speed with the window full; trigger depth derived from the measured speed and exchange size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsSmall"]["kinds"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all(c.get("restoreMs") is not None and c["mb"]>0 for c in r["engine"]["checkpointsSmall"]["kinds"])' "four checkpoint kinds: size, copy and restore time at the small size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsAtFull"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all((c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None) or (not c["fits"] and c["refused"] and c["availableMB"]>0 and c["marginMB"]>0) for c in r["engine"]["checkpointsAtFull"])' "four checkpoint kinds at the full window: copy and restore time, or the refusal with the memory numbers"
ck "$M" 'not r["recurrent"] or all(c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None for c in (json.load(open("'"$B"'")).get("engine",{}).get("checkpointsAtFull",[])))' "hybrid model: the four checkpoint kinds at the full window have a measured copy and restore time (no refusal)"
ck "$M" 'not r["recurrent"] or (lambda t: {"system","rolling"} <= {c["kind"] for c in t if c.get("restoreMs") and c.get("copyMs")})(json.load(open("'"$B"'"))["turns"]["liveCheckpoints"])' "hybrid model: the app's own system and rolling checkpoints at the full window have a copy and restore time"
ck "$B" 'r["engine"]["footprintFullSingleMB"]>0 and r["engine"]["secondContextAtFull"]["footprintMB"]>0 and r["engine"]["footprintFullUnifiedMB"]>0 and r["engine"]["buildOnUnified"]["footprintMB"]>0' "footprint at the trigger: one sequence, with a second context, with a unified build"
ck "$B" 'r["engine"]["turnAtFullWindow"]["replyTokensPerSecond"]>0 and r["engine"]["turnAtFullWindowUnified"]["replyTokensPerSecond"]>0' "reply speed on one sequence and on the unified buffer"
ck "$B" 'r["engine"]["stopAlone"]["n"]>=3 and r["engine"]["stopWithSTT"]["n"]>=3' "stop latency of one prefill chunk, alone and with STT running"
ck "$B" 'r["engine"]["sttInjection"]["error"] is None and r["engine"]["sttInjection"]["trialsInside"]>=3' "the injection ran without error and at least 3 stop trials ran inside the spoken utterance"
if [ $fail = 0 ]; then python3 -I scripts/c01-calibration.py mechanism "$BASEKEY" "$M" && python3 -I scripts/c01-calibration.py baseline "$BASEKEY" "$B"; fi
exit $fail
