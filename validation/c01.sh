#!/usr/bin/env bash
# C01 (context plan 4.4, 4.6): for one model, on the iPhone, the proof of which mechanism gives a background build its cells and
# the baselines of main's build. One model's work is split into parts, and the parts into invocations so each fits 600 s
# (`scripts/c01-model.py --times` lists the keys with their parts and the estimate for each, from the speeds measured on the phone):
#   mech      Mechanism, at a small size with the model's own saved context params, mic isolated: in-place trim of sequence 0 with a
#             position shift and the notes inserted; a second sequence in a unified buffer; a second context on the same weights; the
#             three swap ways; seq_rm back to the system boundary; the prewarm boundary and its first-token gain; the same with an image
#             where the catalog gives the model a projector.
#   single/ctxb/uni  Engine baselines (`full` = all three) at the loaded automatic size (the model selected in the app, its LLM then parked): reading speed with the
#             window full; footprint at the trigger of 4.4 on one sequence, with a second context and with a unified build; the four
#             checkpoint kinds (copy and restore time at the full window where they fit, at a small size always); reply speed on one
#             sequence and on the unified buffer; the stop latency of one prefill chunk alone and with STT running on an injected recording.
#   turns     The app's own turns with the window full, timed from the end of an injected spoken utterance: the turn that reads the window
#             (also the lost-state turn on this build), and the turns after it.
#   turnsa / turnsb  A window read that does not fit one invocation is split over two: `turnsa` reads the first half of the history through the
#             app's own pre-decode and leaves the model loaded; `turnsb` verifies the loaded model, n_ctx and the exact token count `turnsa`
#             left (failing loudly otherwise), then runs the measured turns. The cold whole-window read time is the sum of the two measured parts.
#   override  (default model only) the same turns at one user-override size.
# Usage: validation/c01.sh <key>   (keys: scripts/c01-model.py --list; validate-changed runs one check per key). `<model>+<parts>` runs those parts.
# The build is installed once per batch by the first key, `0-install` (build, `install` + `launch`, whole-.app identity read back and recorded);
# every other key installs nothing and fails with "run c01@0-install first" unless the phone still runs that build. Models are put on the phone by
# scripts/c01-prepare.sh, outside these checks.
# per-model: python3 scripts/c01-model.py --list
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextInitParams.swift Volocal/LLM/ContextSizing.swift Volocal/LLM/LocalLlamaProvider.swift
# covers: Volocal/Vision/VisionContext.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Debug/HarnessCommandsSampling.swift Volocal/Debug/HarnessCommandsTimeline.swift
# covers: scripts/c01-calibration.py scripts/c01-model.py scripts/c01-keys.json scripts/c01-times.json scripts/c01-lib.sh scripts/c01-install-check.sh scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C01/<key>-*.json (the calibration file is built from it, not by a key).
# Every setting the run changes (mic isolation, LLM mode, timeline saving, the model's context size, the history window, the history cap,
# the chat) is put back, to the value it had, on every path out; the loaded model is read back and a wrong state FAILs.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C01"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
. scripts/c01-install-check.sh
c01_resolve "${1:-}"
TAG="${PART//+/-}"
# `full` is `single` + `ctxb` + `uni`: the engine baselines on one sequence, with a second context, and on the unified buffer with the stop trials.
# Split over invocations (a model whose window read is long), the full-depth state is staged through the app container: `single` writes it
# (its copy cost is a cell of its own), `ctxb` and `uni` read it back; `uni` (last) deletes it, and any failure deletes it too.
has() { case "$1" in single|ctxb|uni) [[ "+$PART+" == *"+$1+"* || "+$PART+" == *"+full+"* ]] ;; *) [[ "+$PART+" == *"+$1+"* ]] ;; esac; }
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${C01_TURN_LIMIT_S:-540}"   # the one place the turns command's own limit is set: its wait and the harness call both use it
NCTX="${C01_NCTX:-4096}"          # the user-override size of the override part
MECH="${C01_MECH_NCTX:-2048}"     # the small size the mechanism probes run at (they prove criteria of mechanism, not of size)
MODE0=""; SAVING0=""; CTX0="null"; CAM0=""; SAVED=0
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ $SAVED = 1 ]; then
    [ -n "$SAVING0" ] && $D cmd timeline_saving "{\"on\":$SAVING0}" > "$EV/$KEY-restore-saving.json" 2>&1
    [ -n "$CAM0" ] && $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" > "$EV/$KEY-restore-camera.json" 2>&1
    [ -n "$MODE0" ] && $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" > "$EV/$KEY-restore-mode.json" 2>&1
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":$CTX0}" > "$EV/$KEY-restore-ctx.json" 2>&1
  fi
  # The state the phone must be left in is read back first; the default model is selected again (forced) only when it is not
  # already loaded at its automatic size (after a probe nothing is loaded; after the override part the size is the override).
  verify() {
    $D state > "$EV/$KEY-restore-state.json" 2>&1
    $D cmd get_settings > "$EV/$KEY-restore-settings.json" 2>&1
    $D cmd timeline_saving '{}' > "$EV/$KEY-restore-saving-read.json" 2>&1
    python3 -I - "$EV/$KEY-restore-state.json" "$EV/$KEY-restore-settings.json" "$EV/$KEY-restore-saving-read.json" "$DEF" "$SAVED" "$MODE0" "$SAVING0" "$1" "$CAM0" <<'PY'
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,se,sv=ld(sys.argv[1]),ld(sys.argv[2]),ld(sys.argv[3]); dflt,saved,mode0,saving0,final,cam0=sys.argv[4:10]
b=st["ui"]["brain"]; bad=[]
if b.get("loadState")!="ready": bad.append("model not ready: %s" % b.get("loadState"))
if st["model"].get("activeModelID")!=dflt: bad.append("active model %s, expected %s" % (st["model"].get("activeModelID"), dflt))
if b.get("nCtx")!=b.get("nCtxAuto"): bad.append("context size %s is not the automatic %s" % (b.get("nCtx"), b.get("nCtxAuto")))
if saved=="1":
    if se["llm"]["mode"]!=mode0: bad.append("llm.mode %s, expected %s" % (se["llm"]["mode"], mode0))
    if cam0 and se["camera"]["mode"]!=cam0: bad.append("camera.mode %s, expected %s" % (se["camera"]["mode"], cam0))
    if str(sv["saving"]).lower()!=saving0: bad.append("timeline saving %s, expected %s" % (sv["saving"], saving0))
if bad:
    print(("FAIL restore: " if final=="1" else "restore needs a select: ")+"; ".join(bad)); sys.exit(1)
print("restore verified: %s loaded at its automatic size" % dflt)
PY
  }
  # The staged state file: removed by the last part that uses it (`uni`) and on any failure of a part that wrote or read it.
  if { has single || has ctxb || has uni; } && { [ $rc != 0 ] || has uni; }; then $D cmd ctx_state_delete '{}' > "$EV/$KEY-restore-state-file.json" 2>&1; fi
  # `turnsa` leaves the model loaded for `turnsb` only when it succeeded; a failed or abandoned `turnsa` puts the user's model selection back.
  if has turnsa && [ $rc = 0 ]; then touch "$ROOT/build/c01-turnsa-pending"; echo "left loaded for turnsb (the next invocation restores the selection if it is not turnsb)"; exit $rc; fi
  if ! verify 0; then
    $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-restore-select.json" 2>&1
    verify 1 || rc=1
  fi
  exit $rc
}
trap restore EXIT

# The build is installed once per batch, by `0-install` (the first key). It builds, installs (`install` + `launch`, not `deploy`, whose own
# per-worktree stamp can skip an install), reads the installed build's identity back (a SHA-256 over every regular file of the .app, sorted by
# path) and records it with this lane's fingerprint. Every other key installs nothing: it fails unless the phone still runs that build.
if [ "$PART" = install ]; then
  trap - EXIT
  $D build > "$EV/0-install-build.log" 2>&1 || { echo "FAIL build"; exit 1; }
  APP="$ROOT/build/DerivedData/Build/Products/$CONFIG-iphoneos/Volocal.app"
  LOCAL="$(cd "$APP" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; done | shasum -a 256 | cut -d' ' -f1)"
  PHONE=""; $D ensure >/dev/null 2>&1 && PHONE="$(c01_phone_identity)"
  if [ -n "$PHONE" ] && [ "$PHONE" = "$LOCAL" ]; then echo "install skipped: the phone runs the build just made ($CONFIG)"
  else
    $D install > "$EV/0-install.log" 2>&1 || { echo "FAIL install"; exit 1; }
    $D launch >> "$EV/0-install.log" 2>&1 || { echo "FAIL launch"; exit 1; }
    $D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
    PHONE="$(c01_phone_identity)"
    [ "$PHONE" = "$LOCAL" ] || { echo "FAIL the installed build is not the one just built: built $LOCAL, on the phone ${PHONE:-unreadable}"; exit 1; }
  fi
  c01_install_record "$LOCAL"
  echo "PASS the phone runs this lane's build ($CONFIG, identity ${LOCAL:0:12})"
  exit 0
fi
# Every other key installs nothing. All verify the recorded build and fingerprint; a key without a mech part also verifies that the calibration file in
# the tree is the one bundled in the installed build (the calibration is applied from the mech evidence after the mech keys, then `0-install` runs again).
if has mech; then c01_require_install; else c01_require_install calibration; fi
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed
$D cmd get_settings > "$EV/$KEY-settings0.json" 2>&1
$D cmd timeline_saving '{}' > "$EV/$KEY-saving0.json" 2>&1
PARSED="$(python3 -I - "$EV/$KEY-settings0.json" "$EV/$KEY-saving0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,f=s(sys.argv[1]),s(sys.argv[2]),sys.argv[3]
mode=st["llm"]["mode"]; saving=sv["saving"]
assert isinstance(mode,str) and isinstance(saving,bool)
cam=st["camera"]["mode"]; assert isinstance(cam,str)
print("MODE0=%s SAVING0=%s CTX0=%s CAM0=%s SAVED=1" % (mode, "true" if saving else "false", "'"+json.dumps(st.get("ctxByModelID",{}).get(f))+"'", cam))
PY
)" || { echo "FAIL cannot read the settings to put back (get_settings / timeline_saving): nothing was changed"; exit 1; }
eval "$PARSED"
# The staged state file is removed by every invocation that neither reads it (ctxb, uni) nor is `single`, which writes a new one:
# a `single` that passed and was never followed by `ctxb` or `uni` leaves nothing behind for the next key.
if has single || { ! has ctxb && ! has uni; }; then $D cmd ctx_state_delete '{}' > "$EV/$KEY-prologue-state-file.json" 2>&1; fi
# A `turnsa` that passed leaves its model loaded for `turnsb` (the ordered pair in scripts/c01-keys.json). Any other invocation that finds that
# pending first puts the user's model selection back.
PENDING="$ROOT/build/c01-turnsa-pending"
if [ -f "$PENDING" ] && ! has turnsb; then
  $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-prologue-select.json" 2>&1 && rm -f "$PENDING"
fi
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
# The camera stays as the user has it (default: on request, the projector resident). C01_CAMERA_OFF=1 runs the turns with it off as an extra variant
# (recorded as `camera` in the evidence), to show what the projector costs.
if [ "${C01_CAMERA_OFF:-0}" = 1 ] && { has turns || has turnsa || has turnsb || has override; }; then $D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null; fi
$D cmd timeline_saving '{"on":false}' >/dev/null

# The spoken turns: one that reads the window, then the turns that reuse it (3 on the default model, 2 on the others).
AUD="[]"
if has turns || has turnsa || has turnsb || has override; then
  NTURNS=4          # a warm-up turn, the full-read turn and 2 turns that reuse it (the override part adds a third)
  has override && NTURNS=5
  Q=("Say hello in one short sentence." "What did we talk about most recently and answer in one short sentence" "Tell me one small thing about the number two, in one short sentence."
     "And one more small thing about the number three, in one short sentence." "Last one: a small thing about the number four, in one short sentence.")
  AUD="["
  for ((i=0; i<NTURNS; i++)); do
    xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
      --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c01-q$i.aiff)" --destination Documents/c01-q$i.aiff --quiet >/dev/null 2>&1 \
      || { echo "FAIL copy recording $i"; exit 1; }
    AUD="$AUD\"c01-q$i.aiff\","
  done
  AUD="${AUD%,}]"
fi
# The recording the STT trials run beside: each trial lasts about two chunk times (a chunk in a full unified buffer is seconds), so the
# speech is about 12 s: long enough for the three trials that must fall inside it.
if has uni; then
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "Tell me a long story about a robot who learns to paint on a rainy afternoon, and describe every colour and every brush stroke with care." --gap-ms 300 --rate 150 --out build/utterances/c01-stt.aiff)" \
    --destination Documents/c01-stt.aiff --quiet >/dev/null 2>&1 || { echo "FAIL copy the STT recording"; exit 1; }
fi

TURN='lambda t: t["firstAudioMs"]>0 and t["firstTokenMs"]>0 and len(t["heard"])>0'
if has override; then
  # The default model's turns at the user-override size.
  $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$NCTX}}" >/dev/null
  $D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$KEY-select-override.json" 2>&1
  $D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD,\"limitS\":300}" 320 > "$EV/$KEY-turns-override.json" 2>&1 || { echo "FAIL ctx_matrix turns (override size): $(head -c 300 "$EV/$KEY-turns-override.json")"; exit 1; }
  python3 -I - "$EV" "$KEY" <<'PY'
import json,sys
ev,key=sys.argv[1:3]
d=json.load(open(f"{ev}/{key}-turns-override.json")); json.dump({"turnsOverride":d.get("result",d)},open(f"{ev}/{key}-override.json","w"),indent=1)
PY
  O="$EV/$KEY-override.json"
  echo "== first-word delay at the user-override size ($BASEKEY, n=$NCTX)"
  ck "$O" 'r["turnsOverride"]["nCtx"]==int("'"$NCTX"'") and ('"$TURN"')(r["turnsOverride"]["turns"]["turnFullRead"]) and all(('"$TURN"')(t) for t in r["turnsOverride"]["turns"]["turnReuse"])' "turns at the user-override size: first token and first audio from the end of the spoken utterance"
  exit $fail
fi

# Parts at the automatic size: no user value for this model.
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":null}" >/dev/null
if { has mech && ! has single && ! has ctxb && ! has uni && ! has turns && ! has turnsa && ! has turnsb; } || has turnsb; then :
else $D cmd select_model "{\"id\":\"$FILE\",\"force\":true}" 300 > "$EV/$KEY-select.json" 2>&1; fi
if has turns; then
  $D cmd ctx_matrix "{\"part\":\"turns\",\"audios\":$AUD,\"limitS\":$TURN_LIMIT}" $((TURN_LIMIT+20)) > "$EV/$KEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns: $(head -c 300 "$EV/$KEY-turns.json")"; exit 1; }
fi
if has turnsa; then
  $D cmd ctx_matrix "{\"part\":\"turns\",\"phase\":\"a\",\"audios\":$AUD,\"limitS\":$TURN_LIMIT}" $((TURN_LIMIT+20)) > "$EV/$KEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns phase a: $(head -c 300 "$EV/$KEY-turns.json")"; exit 1; }
fi
if has turnsb; then
  rm -f "$ROOT/build/c01-turnsa-pending"   # consumed: turnsb is the pair's second half
  # `turnsa` must have just run: what it left is read from its evidence and verified against the app before anything is measured.
  AEV="$EV/$BASEKEY+turnsa-turns.json"
  [ -s "$AEV" ] || { echo "FAIL turnsb needs turnsa to have run first: $AEV is missing"; exit 1; }
  BARGS="$(python3 -I - "$AEV" "$FILE" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps({"expectTokens":r["leftTokens"],"expectNCtx":r["nCtx"],"expectModel":sys.argv[2],"aPrefillMs":r["a"]["prefillMs"]}))
PY
)" || { echo "FAIL cannot read what turnsa left ($AEV)"; exit 1; }
  $D cmd ctx_matrix "{\"part\":\"turns\",\"phase\":\"b\",\"audios\":$AUD,\"limitS\":$TURN_LIMIT,${BARGS:1}" $((TURN_LIMIT+20)) > "$EV/$KEY-turns.json" 2>&1 || { echo "FAIL ctx_matrix turns phase b: $(head -c 400 "$EV/$KEY-turns.json")"; exit 1; }
fi
if has mech || has single || has ctxb || has uni; then
  MECHB=false; ENGB=false; SINGB=false; CTXBB=false; UNIB=false; has mech && MECHB=true; has single && SINGB=true; has ctxb && CTXBB=true; has uni && UNIB=true
  { has single || has ctxb || has uni; } && ENGB=true
  EXTRA=""
  # The state file is used when a part that writes it and a part that reads it are different invocations.
  if { has single && ! has uni; } || { { has ctxb || has uni; } && ! has single; }; then EXTRA="$EXTRA,\"stateFile\":\"harness/c01-state.bin\""; fi
  if { has ctxb || has uni; } && ! has single; then
    # The single part's depth and build, from its evidence: the same trigger, not one derived again here.
    SEV="$(ls -t "$EV"/"$BASEKEY"*-baseline.json 2>/dev/null | while read -r f; do python3 -I -c "import json,sys;d=json.load(open('$f'));r=d.get('result',d);sys.exit(0 if 'stagedState' in r.get('engine',{}) else 1)" && { echo "$f"; break; }; done)"
    [ -n "$SEV" ] || { echo "FAIL no single part has staged its state for this model (run the single part first)"; exit 1; }
    read -r E_DEPTH E_BUILD < <(python3 -I -c "import json;d=json.load(open('$SEV'));t=d.get('result',d)['engine']['stagedState'];print(t['depth'],t['buildTokens'])")
    EXTRA="$EXTRA,\"expectDepth\":$E_DEPTH,\"expectBuild\":$E_BUILD"
  fi
  $D cmd ctx_matrix "{\"part\":\"probe\",\"file\":\"$FILE\",\"nCtx\":$MECH,\"mechanism\":$MECHB,\"engine\":$ENGB,\"single\":$SINGB,\"ctxb\":$CTXBB,\"unified\":$UNIB,\"audio\":\"c01-stt.aiff\"$EXTRA}" 560 > "$EV/$KEY-probe.json" 2>&1 || { echo "FAIL ctx_matrix probe: $(head -c 300 "$EV/$KEY-probe.json")"; exit 1; }
fi
rm -f "$EV/$KEY-probe.json.stale"
python3 -I - "$EV" "$KEY" "$BASEKEY" "$PART" <<'PY'
import json,sys,os
ev,key,base,part=sys.argv[1:5]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
out={}
if os.path.exists(f"{ev}/{key}-probe.json"):
    p=ld("probe"); out.update({k:v for k,v in p.items() if k in ("mechanism","engine")})
if "mechanism" in out: json.dump(out["mechanism"],open(f"{ev}/{key}-mechanism.json","w"),indent=1)
if os.path.exists(f"{ev}/{key}-turns.json"): out["turns"]=ld("turns")
json.dump({k:v for k,v in out.items() if k!="mechanism"},open(f"{ev}/{key}-baseline.json","w"),indent=1)
json.dump(out,open(f"{ev}/{key}-all.json","w"),indent=1)
PY
M="$EV/$KEY-mechanism.json"; B="$EV/$KEY-baseline.json"

if has mech; then
echo "== mechanism ($BASEKEY, n=$MECH)"
ck "$M" 'not any(isinstance(v,dict) and "error" in v for v in r.values())' "no probe section failed"
ck "$M" 'r["single"]["referenceTokens"]>0 and r["segments"]["rebuilt"]>0' "reference reply produced from the rebuilt prompt"
ck "$M" 'isinstance(r["inPlace"].get("removeAccepted"),bool) and isinstance(r["systemTrim"].get("accepted"),bool)' "in-place trim and the system-boundary trim each accepted or refused, recorded"
ck "$M" 'not r["inPlace"].get("insertAccepted") or (r["inPlace"]["positionsAsFreshPrompt"] and "replyIdentical" in r["inPlace"])' "an accepted trim, shift and notes insert leave the positions of a fresh prompt; the reply comparison is recorded (an insert llama.cpp refuses is recorded with its return code)"
ck "$M" '(r["inPlace"].get("insertAccepted") is True) or r["inPlace"].get("removeAccepted") is False or r["inPlace"].get("shiftAccepted") is False or (r["inPlace"].get("insertAccepted") is False and "rc=" in r["inPlace"]["insertError"])' "a refused insert carries llama.cpp's return code and the positions asked"
ck "$M" 'r["sharedCells"]["turnReuseKept"] and r["sharedCells"]["buildTokens"]==r["segments"]["rebuilt"]' "unified buffer: the build took its cells beside sequence 0 and a turn after it kept its reuse"
ck "$M" 'r["secondContext"]["createdMB"]>=0 and "stateSetMs" in r["secondContext"]' "second context: memory and state copy into sequence 0 measured"
ck "$M" 'r["prewarmBoundary"]["boundaryTokens"]>0 and r["prewarm"]["firstTokenWithPrewarmMs"]["n"]>=3' "prewarm boundary found and first token measured with and without it"
ck "$M" 'r["verdict"]["proven"] and r["verdict"]["swapWay"] is not None' "a mechanism and a swap way are proven: $(python3 -I -c "import json;r=json.load(open('$M'));print(r['verdict']['mechanismLabel'],'/ swap',r['verdict']['swapLabel'])" 2>/dev/null)"
if [ "$KIND" = vision ]; then
  ck "$M" 'r["vision"]["status"]=="measured" and r["vision"]["imageEncodeMs"]>=0 and r["vision"]["turnReuseKept"] and all(w["verified"] for w in r["vision"]["swaps"] if w["way"]==r["verdict"]["swapWay"])' "vision context: image encode time, a job beside the conversation keeps turn reuse, the chosen swap way verified with an image"
else
  ck "$M" 'r["vision"]["status"]=="notApplicable"' "the catalog gives this model no projector: vision not applicable"
fi
fi
# The spread bound: a window read's band speeds differ by the depth effect; the recorded ratios of fast to slow band (scripts/c01-times.json,
# `bandRatios`: 243 against 113 tok/s on qwen3.5-2b, 2.2), widened by the largest run-to-run spread of repeated runs and rounded up, is the bound (`c01-model.py --spread-bound`). The artifact it guards against read 300x apart
# (a decode timed before its GPU work ended).
SPREAD="$(python3 -I scripts/c01-model.py --spread-bound)"
if has single; then
echo "== engine baselines, one sequence ($BASEKEY, automatic size)"
ck "$B" '"singleError" not in r["engine"] and "checkpointsSmallError" not in r["engine"]' "no single-sequence engine phase failed (a failure keeps what was measured and its return code, positions and memory)"
ck "$B" '(lambda big: len(big)>=1 and r["engine"]["trigger"]["depth"]>0 and min(b["tokensPerSecond"] for b in big)<=r["engine"]["readTokensPerSecondFull"]<=max(b["tokensPerSecond"] for b in big) and max(b["tokensPerSecond"] for b in big)<='"$SPREAD"'*min(b["tokensPerSecond"] for b in big) and abs(sum(b["tokens"] for b in big)/(sum(b["ms"] for b in big)/1000)-r["engine"]["readTokensPerSecondFull"])<1)([b for b in r["engine"]["fill"]["bands"] if b["tokens"]>=r["engine"]["single"]["chunk"]])' "reading speed with the window full is tokens over time across the bands of at least one chunk, inside the spread of those bands (no band more than ${SPREAD}x another)"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsSmall"]["kinds"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all(c.get("restoreMs") is not None and c["mb"]>0 for c in r["engine"]["checkpointsSmall"]["kinds"])' "four checkpoint kinds: size, copy and restore time at the small size"
ck "$B" 'sorted(c["kind"] for c in r["engine"]["checkpointsAtFull"])==sorted(["system","rolling","turn","beforeLastFrame"]) and all((c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None) or (not c["fits"] and c["refused"] and c["availableMB"]>0 and c["marginMB"]>0) for c in r["engine"]["checkpointsAtFull"])' "four checkpoint kinds at the full window: copy and restore time, or the refusal with the memory numbers"
ck "$B" 'not r["engine"]["recurrent"] or all(c["fits"] and c.get("restoreMs") is not None and c.get("getMs") is not None for c in r["engine"]["checkpointsAtFull"])' "hybrid model: the four checkpoint kinds at the full window have a measured copy and restore time (no refusal)"
ck "$B" 'r["engine"]["footprintFullSingleMB"]>0' "footprint at the trigger on one sequence"
ck "$B" 'r["engine"]["turnAtFullWindow"]["replyTokens"]==r["engine"]["turnAtFullWindow"]["replyTokensAsked"] and r["engine"]["turnAtFullWindow"]["replyTokensPerSecond"]>0' "reply speed on one sequence at the full window: every asked token decoded"
if ! has uni; then ck "$B" 'r["engine"]["stagedState"]["mb"]>0 and r["engine"]["stagedState"]["writeMs"]>0' "the full-depth state was staged through the app container (its write cost recorded)"; fi
fi
if has ctxb; then
echo "== engine baselines, second context ($BASEKEY, automatic size)"
ck "$B" 'r["engine"]["secondContextAtFull"]["footprintMB"]>0 and r["engine"]["secondContextAtFull"]["buildTokens"]>0' "footprint at the trigger with a second context"
if ! has single; then ck "$B" 'r["engine"]["stateCopy"]["restoreMs"]>0 and r["engine"]["stateCopy"]["readMs"]>=0 and r["engine"]["stateCopy"]["depth"]==int("'"$E_DEPTH"'")' "the staged state was read back and restored to the single part's depth (the state-copy cost is its own cell)"; fi
fi
if has uni; then
echo "== engine baselines, unified buffer ($BASEKEY, automatic size)"
ck "$B" '"unifiedError" not in r["engine"]' "the unified phase did not fail (a failure keeps its return code, positions and memory)"
ck "$B" 'r["engine"]["footprintFullUnifiedMB"]>0 and r["engine"]["buildOnUnified"]["footprintMB"]>0' "footprint at the trigger with a unified build"
if ! has single; then ck "$B" 'r["engine"]["unifiedFilledFrom"]=="single context state" and r["engine"]["restoreIntoUnifiedMs"]>0 and r["engine"]["stateCopyRead"]["readMs"]>=0 and r["engine"]["buildOnUnified"]["tokens"]==int("'"$E_BUILD"'") and r["engine"]["buildOnUnified"]["mainPositionMax"]==int("'"$E_DEPTH"'")-1' "the unified part used the single part's staged state, depth and build (not a trigger of its own); the state-copy cost is its own cell"; fi
ck "$B" 'r["engine"]["turnAtFullWindowUnified"]["replyTokens"]==r["engine"]["turnAtFullWindowUnified"]["replyTokensAsked"] and r["engine"]["turnAtFullWindowUnified"]["replyTokensPerSecond"]>0' "reply speed on the unified buffer at the full window: every asked token decoded"
ck "$B" 'r["engine"]["stopAlone"]["n"]>=3 and r["engine"]["stopWithSTT"]["n"]>=3' "stop latency of one prefill chunk, alone and with STT running"
ck "$B" 'r["engine"]["sttInjection"]["error"] is None and r["engine"]["sttInjection"]["trialsInside"]>=3' "the injection ran without error and at least 3 stop trials ran inside the spoken utterance"
fi
if has turns || has turnsb; then
echo "== turns ($BASEKEY, automatic size)"
ck "$B" '('"$TURN"')(r["turns"]["turns"]["turnFullRead"]) and r["turns"]["turns"]["turnFullRead"]["promptTokens"]>0.5*r["turns"]["nCtx"]' "the full-read turn (also the lost-state turn) read a window-sized prompt; first audio timed from the end of the spoken utterance"
ck "$B" 'len(r["turns"]["turns"]["turnReuse"])>=2 and all(('"$TURN"')(t) and t["reused"]>0.5*r["turns"]["nCtx"] for t in r["turns"]["turns"]["turnReuse"])' "normal turns at the full window (the first is the turn after the full read) reuse the state and reach first audio"
ck "$B" 'not r["turns"]["recurrent"] or (lambda t: {"system","rolling"} <= {c["kind"] for c in t if c.get("restoreMs") is not None and c.get("copyMs") is not None})(r["turns"]["liveCheckpoints"])' "hybrid model: the app's own system and rolling checkpoints at the full window have a copy and restore time"
fi
if has turnsa; then
echo "== turns, first half ($BASEKEY)"
ck "$EV/$KEY-turns.json" 'r["leftTokens"]>0 and r["a"]["prefillMs"]>0' "the first half of the window was read through the pre-decode and left a rolling checkpoint of the exact token count recorded"
fi
if has single && has turns; then ck "$B" 'r["turns"]["nCtx"]==r["engine"]["nCtx"]' "turns and engine ran at the same loaded size"; fi
# What this key measured is its evidence under docs/ai/evidence/C01/; the bundled calibration is built from the evidence of passed keys by
# scripts/c01-calibration-verify.py --apply (after the mech keys), never by a key.
exit $fail
