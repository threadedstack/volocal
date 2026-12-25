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
# Time, step by step (pessimistic: every model reads at 280 tok/s; the default model measures 327 to 417), from `scripts/c01-model.py --times`:
#   setup 1.05 min (build and identity check 0.5, select 0.25, recordings 0.3) is paid by every invocation;
#   turns: one read of the whole window n/280 + 2 reuse turns (3 on the default model) x 0.3;
#   probe: weights 0.1 + mechanism at 2,048 cells (0.6, 1.1 with the image) + small checkpoints 0.2 + single context filled to the trigger
#     depth (0.8 n/280) + full-window copies 0.1 + second-context build and unified build (2 x 0.18 n/280) + unified restore, trials 0.7.
#   A model whose one invocation would pass 8 minutes is split: `<key>` runs the probe, `<key>+turns` the turns. Estimates now:
#     qwen3.5-2b-q4_k_s 5.7 + 4.0 (+turns), `+override` 2.1; qwen3.5-2b-q4_k_m 7.6; qwen3-1.7b 4.9; gemma-3-1b 7.6;
#     llama-3.2-1b 6.2 + 4.7 (+turns); llama-3.2-3b 3.8; lfm2.5-2.6b 6.1 + 4.5 (+turns). Total about 57 minutes for the 11 keys.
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
  # Nothing is loaded after the probe, so this loads the default. After the override run the default is loaded at the override size: forced.
  if [ "$PART" = override ]; then $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 >/dev/null 2>&1
  else $D cmd select_model "{\"id\":\"$DEF\"}" 300 >/dev/null 2>&1; fi
}
trap restore EXIT

# The app is installed only when what is on the phone differs from what was just built: the identity is a SHA-256 over the whole
# .app (every regular file, sorted by path, each with its own hash), so a resource-only change cannot match falsely. The install is
# `install` + `launch` (not `deploy`, whose own per-worktree stamp can skip the install); the identity is read again and a difference FAILs.
$D build > "$EV/$BASEKEY-build.log" 2>&1 || { echo "FAIL build"; exit 1; }
APP="$ROOT/build/DerivedData/Build/Products/$CONFIG-iphoneos/Volocal.app"
LOCAL="$(cd "$APP" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done | shasum -a 256 | cut -d' ' -f1)"
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
PHONE=""; $D ensure >/dev/null 2>&1 && PHONE="$(phone_identity)"
if [ -n "$PHONE" ] && [ "$PHONE" = "$LOCAL" ]; then echo "install skipped: the phone runs the build just made ($CONFIG)"
else
  $D install > "$EV/$BASEKEY-install.log" 2>&1 || { echo "FAIL install"; exit 1; }
  $D launch >> "$EV/$BASEKEY-install.log" 2>&1 || { echo "FAIL launch"; exit 1; }
  $D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
  PHONE="$(phone_identity)"
  [ "$PHONE" = "$LOCAL" ] || { echo "FAIL the installed build is not the one just built: built $LOCAL, on the phone ${PHONE:-unreadable}"; exit 1; }
fi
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
case "$PART" in full|turns)
  $D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD}" 540 > "$EV/$BASEKEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns: $(head -c 300 "$EV/$BASEKEY-turns.json")"; exit 1; } ;;
esac
case "$PART" in full|probe)
  $D cmd ctx_matrix "{\"part\":\"probe\",\"file\":\"$FILE\",\"nCtx\":$MECH,\"audio\":\"c01-stt.aiff\"}" 540 > "$EV/$BASEKEY-probe.json" 2>&1 || { echo "FAIL ctx_matrix probe: $(head -c 300 "$EV/$BASEKEY-probe.json")"; exit 1; } ;;
esac
python3 -I - "$EV" "$BASEKEY" "$PART" <<'PY'
import json,sys
ev,key,part=sys.argv[1:4]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
out={}
if part in ("full","probe"):
    p=ld("probe"); out["mechanism"]=p["mechanism"]; out["engine"]=p["engine"]
    json.dump(p["mechanism"],open(f"{ev}/{key}-mechanism.json","w"),indent=1)
if part in ("full","turns"): out["turns"]=ld("turns")
json.dump({k:v for k,v in out.items() if k!="mechanism"},open(f"{ev}/{key}-baseline-{part}.json","w"),indent=1)
json.dump(out,open(f"{ev}/{key}-{part}.json","w"),indent=1)
PY
M="$EV/$BASEKEY-mechanism.json"; B="$EV/$BASEKEY-baseline-$PART.json"
TURN='lambda t: t["firstAudioMs"]>0 and t["firstTokenMs"]>0 and len(t["heard"])>0'

if [ "$PART" = full ] || [ "$PART" = probe ]; then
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
echo "== engine baselines ($BASEKEY, automatic size)"
ck "$B" 'r["engine"]["readTokensPerSecondFull"]>0 and len(r["engine"]["fill"]["bands"])>=3 and r["engine"]["trigger"]["depth"]>0' "reading speed with the window full; trigger depth derived from the measured speed and exchange size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsSmall"]["kinds"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all(c.get("restoreMs") is not None and c["mb"]>0 for c in r["engine"]["checkpointsSmall"]["kinds"])' "four checkpoint kinds: size, copy and restore time at the small size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsAtFull"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all((c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None) or (not c["fits"] and c["refused"] and c["availableMB"]>0 and c["marginMB"]>0) for c in r["engine"]["checkpointsAtFull"])' "four checkpoint kinds at the full window: copy and restore time, or the refusal with the memory numbers"
ck "$M" 'not r["recurrent"] or all(c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None for c in json.load(open("'"$B"'"))["engine"]["checkpointsAtFull"])' "hybrid model: the four checkpoint kinds at the full window have a measured copy and restore time (no refusal)"
ck "$B" 'r["engine"]["footprintFullSingleMB"]>0 and r["engine"]["secondContextAtFull"]["footprintMB"]>0 and r["engine"]["footprintFullUnifiedMB"]>0 and r["engine"]["buildOnUnified"]["footprintMB"]>0' "footprint at the trigger: one sequence, with a second context, with a unified build"
ck "$B" 'r["engine"]["turnAtFullWindow"]["replyTokensPerSecond"]>0 and r["engine"]["turnAtFullWindowUnified"]["replyTokensPerSecond"]>0' "reply speed on one sequence and on the unified buffer"
ck "$B" 'r["engine"]["stopAlone"]["n"]>=3 and r["engine"]["stopWithSTT"]["n"]>=3' "stop latency of one prefill chunk, alone and with STT running"
ck "$B" 'r["engine"]["sttInjection"]["error"] is None and r["engine"]["sttInjection"]["trialsInside"]>=3' "the injection ran without error and at least 3 stop trials ran inside the spoken utterance"
fi
if [ "$PART" = full ] || [ "$PART" = turns ]; then
echo "== turns ($BASEKEY, automatic size)"
ck "$B" '('"$TURN"')(r["turns"]["turns"]["turnFullRead"]) and r["turns"]["turns"]["turnFullRead"]["promptTokens"]>0.5*r["turns"]["nCtx"]' "the full-read turn (also the lost-state turn) read a window-sized prompt; first audio timed from the end of the spoken utterance"
ck "$B" 'all(('"$TURN"')(t) and t["reused"]>0.5*r["turns"]["nCtx"] for t in r["turns"]["turns"]["turnReuse"])' "normal turns at the full window (the first is the turn after the full read) reuse the state and reach first audio"
ck "$B" 'not r["turns"]["recurrent"] or (lambda t: {"system","rolling"} <= {c["kind"] for c in t if c.get("restoreMs") is not None and c.get("copyMs") is not None})(r["turns"]["liveCheckpoints"])' "hybrid model: the app's own system and rolling checkpoints at the full window have a copy and restore time"
fi
if [ "$PART" = full ]; then ck "$B" 'r["turns"]["nCtx"]==r["engine"]["nCtx"]' "turns and engine ran at the same loaded size"; fi
if [ $fail = 0 ]; then
  [ "$PART" = full ] || [ "$PART" = probe ] && python3 -I scripts/c01-calibration.py mechanism "$BASEKEY" "$M"
  python3 -I scripts/c01-calibration.py baseline "$BASEKEY" "$B"
fi
exit $fail
