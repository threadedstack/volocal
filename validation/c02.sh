#!/usr/bin/env bash
# C02 (context plan 4.4, 4.5, 4.6) on the iPhone, one model per invocation: the prewarm, the background build (a build is started by the harness
# command `side_build`), the swap, the stops, and the turns around them, at a small user-override size (the criteria are of mechanism, not of size;
# the full-size step is validation/c02-full.sh). Run on Qwen3.5 (the default, hybrid), on the plain-KV catalog model and on the thinking-mode
# catalog model. The mechanism of each model is what C01 proved (Volocal/Resources/context-calibration.json); a model with none proven fails here.
#   after a prewarm the turn reuses exactly what the prewarm read (`reused` = the boundary, the turn reads only its new message);
#   a turn injected while a build is being read: sequence 0 is reused in full, the job stops, and later finishes from its saved progress
#     (every cell of the build is read once);
#   a prompt built in the background and swapped is reused in full by the next turn;
#   a reply whose stored text changes during a build: the build goes back to the last matching point and the swapped prompt is the canonical render;
#   a memory warning mid-job and mid-conversation, and background and return: the next turn answers and stays in the window, and no raw-window
#     rebuild job runs (the step-form prompt after a lost sequence needs the notes of C04: see docs/ai/gaps.md);
#   spoken turns: first token and first audio reached, no audio underruns (AU03), and the turn that interrupts a build
#     reported with the stop latency.
# Usage: validation/c02.sh <model key>   (scripts/c01-model.py --list; the three keys of the per-model line)
# per-model: python3 scripts/c02-model.py --list c02
# Two parts per model, each under the derived limit (scripts/c02-model.py --times): `<key>` (steps 1-6: prewarm, build, swap, stops, barge-in, memory
# warning and return) and `<key>+spoken` (step 7). The install is c01@0-install's.
# covers: Volocal/LLM/ContextBudget.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/LlamaContext+Jobs.swift Volocal/LLM/BackgroundWork.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LLMRouter.swift
# covers: Volocal/LLM/ContextProbe.swift Volocal/LLM/ContextInitParams.swift Volocal/LLM/PromptAssembly.swift Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Debug/HarnessCommandsBackground.swift Volocal/Debug/HarnessCommandsContext.swift Volocal/Resources/context-calibration.json
# covers: scripts/c01-install-check.sh scripts/c01-model.py scripts/c01-lib.sh scripts/c02-model.py scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/C02/<key>-*.json.
# Every setting the run changes (LLM mode, mic isolation, camera, timeline saving, the model's context size, reply length, the
# chat) is put back on every path out.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C02"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
export CONFIG="${CONFIG:-Perf}"
fail=0
. scripts/c01-lib.sh
# `SECTION` is this script's part: c01_resolve below sets its own `PART` (the C01 part of the model), which is another thing and used to overwrite this one.
RAW="${1:-}"; SECTION=main; case "$RAW" in *+spoken) SECTION=spoken ;; esac
c01_resolve "${RAW%%+*}"
KEY="$RAW"
NCTX="${C02_NCTX:-4096}"            # the user-override size (the one C01 measured its override baseline at)
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
TURN_LIMIT="${C02_TURN_LIMIT_S:-120}"
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$KEY-$n.json" 2>&1; }
# A value out of an evidence file: `j <name> '<python expression over r>'`.
j() { python3 -I - "$EV/$KEY-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}

# 0. The model must have a proven mechanism (C01) and be on the phone.
python3 -I - "$BASEKEY" <<'PY' || { echo "FAIL $KEY has no proven build mechanism in Volocal/Resources/context-calibration.json: run C01 for it first"; exit 1; }
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
sys.exit(0 if m.get("mechanism") in (1,2,3) else 1)
PY
# The build and its bundled C01 calibration are installed by c01@0-install; this check fails unless the phone still runs that build and the calibration in the tree is the one bundled in it ("reinstall").
. scripts/c01-install-check.sh
c01_require_install calibration
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c01_require_installed

# What goes back on every path out.
c settings0 get_settings; c saving0 timeline_saving '{}'; c cfg0 llm_config '{}'
PARSED="$(python3 -I - "$EV/$KEY-settings0.json" "$EV/$KEY-saving0.json" "$EV/$KEY-cfg0.json" "$FILE" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,sv,cf,f=s(sys.argv[1]),s(sys.argv[2]),s(sys.argv[3]),sys.argv[4]
print("MODE0=%s SAVING0=%s CAM0=%s CTX0='%s' TOK0=%s" % (st["llm"]["mode"], "true" if sv["saving"] else "false", st["camera"]["mode"], json.dumps(st.get("ctxByModelID",{}).get(f)), cf["maxTokens"]))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd side_build_cancel >/dev/null 2>&1
  $D cmd reset_chat >/dev/null 2>&1; $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd llm_config "{\"maxTokens\":$TOK0}" >/dev/null 2>&1
    $D cmd timeline_saving "{\"on\":$SAVING0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":$CTX0}" >/dev/null 2>&1
    $D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/$KEY-restore-select.json" 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1

# 1. The model at the override size, a short reply setting.
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd timeline_saving '{"on":false}' >/dev/null
# The saved conversation of earlier runs is erased: its notes would be written by the background jobs, one after another, ahead of the prewarm the waits below need.
$D cmd timeline_erase '{}' >/dev/null
$D cmd set_setting "{\"key\":\"ctxByModelID.$FILE\",\"value\":{\"nCtx\":$NCTX}}" >/dev/null
c select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
c llm llm_config '{"maxTokens":64}'
$D cmd reset_chat >/dev/null
c s0 bg_state
echo "== $BASEKEY at n=$NCTX"
ck "$EV/$KEY-s0.json" 'r["mechanism"] is not None and r["nCtx"]==int("'"$NCTX"'")' "the model loaded at the override size with a proven mechanism: $(j s0 'r["mechanismLabel"]')"
MECH="$(j s0 'r["mechanism"]')"
INPLACE=0; [ "$MECH" = 1 ] && INPLACE=1

# A conversation of whole exchanges filling about half of the window, then the turns that follow are real ones through the LLM.
c budget0 budget_state
EXCH="$(python3 -I - "$EV/$KEY-budget0.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(max(2, int(r["H"]*0.5)//(2*60)))
PY
)"
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":$TURN_LIMIT}" $((TURN_LIMIT+20)); }

if [ $SECTION = main ]; then
c seed bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60}"
turn t1 "Say hello in one short sentence."
turn t2 "Tell me one small thing about the number two, in one short sentence."
# 2. Prewarm: once the reply is final, the break reads the stored form of the last exchange up to the next user message.
c w1 bg_wait '{"for":"prewarm","timeout":120}' 140
ck "$EV/$KEY-w1.json" 'r["reached"]' "the prewarm finished in the break after the reply"
c st1 bg_state
BOUND="$(j st1 'r["lanes"]["live"]')"
T3="And one more small thing about the number three, in one short sentence."
turn t3 "$T3"
c st2 bg_state
c tail bg_tail "{\"skip\":$BOUND}"
ck "$EV/$KEY-st2.json" 'r["lastPrefix"]["reused"]==int("'"$BOUND"'") and int("'"$BOUND"'")>0 and r["lastPrefix"]["total"]>r["lastPrefix"]["reused"]' "after a prewarm the turn reused exactly what the prewarm read ($BOUND of the prompt's tokens)"
ck "$EV/$KEY-tail.json" 'r["tail"].startswith("'"$T3"'") and r["tokens"]+r["prefilledOpenerTokens"]==int("'"$(j st2 'r["lastPrefix"]["total"]-r["lastPrefix"]["reused"]')"'")' "reused == promptTokens - new user tokens: what the turn read is the new user message and what follows it ($(j tail 'r["tokens"]') tokens, and the mood opener the turn prefilled with it: $(j tail 'r["prefilledOpenerTokens"]'))"

# 3. A build is started (side_build); a turn injected while it is being read: sequence 0 is reused in full and the job later finishes from its progress.
c w2 bg_wait '{"for":"prewarm","timeout":120}' 140
c st3 bg_state
LIVE3="$(j st3 'r["lanes"]["live"]')"; SWAPS3="$(j st3 'r["swaps"]+r["inPlaceRewrites"]')"
# The turn is injected while the build is being read (its prefill), and at its first token (its decode) the build still holds its cells. The build is
# observed running (the job running, cells in its lane) and the turn injected from the app at that moment: the round trip of a command cannot let it end first.
if [ $INPLACE = 0 ]; then
  c sb1 side_build '{"leaving":1,"timeout":60,"during":{"turn":"Tell me a small thing about the number four, in one short sentence."}}' 140
  ck "$EV/$KEY-sb1.json" 'r["injected"] and r["during"]["running"]=="build-read" and r["during"]["buildCells"]>0' "the turn arrived while the build was being read ($(j sb1 'r["during"]["buildCells"]') cells in the build lane)"
else
  c sb1 side_build '{"leaving":1}' 30
  c t4 timeline_turn '{"text":"Tell me a small thing about the number four, in one short sentence.","until":"firstToken"}' 140
fi
c st4d bg_state
if [ $INPLACE = 0 ]; then ck "$EV/$KEY-st4d.json" 'r["lanes"]["build"]>0' "while the turn decodes its reply the build's cells are still resident beside it (the job stopped, its progress kept)"; fi
c wt4 wait_turn '{"timeout":120}' 140
c st4 bg_state
ck "$EV/$KEY-st4.json" 'r["lastPrefix"]["reused"]>=int("'"$LIVE3"'") and r["idle"]["stops"].get("turn",0)>=1' "a turn injected during the build: sequence 0 was reused in full ($LIVE3 tokens) and the job was stopped by the turn"
c w4 bg_wait "{\"for\":\"swap\",\"after\":$SWAPS3,\"timeout\":180}" 200
c st5 bg_state
ck "$EV/$KEY-w4.json" 'r["reached"]' "the job went on in the breaks and swapped the build"
if [ $INPLACE = 0 ]; then
  ck "$EV/$KEY-st5.json" 'r["lastBuild"]["cellsRead"]==r["lastSwap"]["entries"] and r["jobs"]["build-read"]["restarts"]==0' "the job finished from its saved progress: every cell of the swapped prompt ($(j st5 'r["lastSwap"]["entries"]')) was read once"
fi

# 4. A prompt built in the background and swapped is reused in full by the next turn.
c w5 bg_wait '{"for":"prewarm","timeout":120}' 140
ENT="$(j st5 'r["lastSwap"]["entries"] if r.get("lastSwap") else 0')"
turn t5 "Tell me a small thing about the number five, in one short sentence."
c st6 bg_state
ck "$EV/$KEY-st6.json" 'r["lastPrefix"]["reused"]>=int("'"$ENT"'")-1 and int("'"$ENT"'")>0' "the next turn after the swap reused the swapped prompt ($ENT tokens)"

# 5. A real barge-in during a build: the reply being spoken is cut by the user's voice (the path validation/a02b.sh drives); the build reads only final
#    exchanges, so it takes the cut reply as it was stored, and the swapped prompt is the canonical render.
if [ $INPLACE = 0 ]; then
  push() { xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal --source "$1" --destination "Documents/$2" --quiet >/dev/null 2>&1; }
  push "$(scripts/make-utterance.sh "Stop wait tell me about the moon" --gap-ms 300 --rate 150 --out build/utterances/c02-stop.aiff)" c02-stop.aiff || { echo "FAIL copy the barge recording"; exit 1; }
  # The build the barge-in interrupts is made long by construction: the window is filled to the room the budget leaves (`window_fill`: its terms measured, no
  # turn to learn it), so the build reads nearly all of it. The story turn below reads the window; the build then outlasts the recording, which is asserted
  # from the app's state (cells left when the stop was requested, and the build's read time at the measured rate against the recording's length).
  c wfill window_fill '{"turns":1}' 120
  # The story is long enough to be spoken while the build is read: the reply setting the user had (its length is the room `window_fill` left for it).
  c llmstory llm_config "{\"maxTokens\":$TOK0}"
  c st7 bg_state; SWAPS7="$(j st7 'r["swaps"]')"
  c listen listen_wait '{}' 40
  ck "$EV/$KEY-listen.json" 'r["listening"]' "the speech recogniser is up before the recording is injected"
  $D cmd inject_transcript '{"text":"Tell me a long story about a dragon who learns to bake bread in a mountain village, with at least fifteen sentences."}' >/dev/null
  c wb wait_burst '{"timeout":60,"minBurstMs":1300}' 70
  # The recording is injected from the app while the build is observed being read: the barge-in arrives with the build in progress.
  c sb2 side_build '{"leaving":2,"timeout":60,"during":{"audio":"c02-stop.aiff"}}' 140
  ck "$EV/$KEY-sb2.json" 'r["injected"] and r["during"]["running"]=="build-read" and r["during"]["buildCells"]>0' "the barge-in recording was injected while the build was being read ($(j sb2 'r["during"]["buildCells"]') cells in the build lane)"
  c st8a bg_state
  ck "$EV/$KEY-st8a.json" 'r["idle"]["stops"].get("barge-in",0)>=1' "the job was stopped by the confirmed barge-in"
  [ $fail = 0 ] || exit 1   # a barge-in that was not confirmed leaves nothing below to wait for
  c llmback llm_config '{"maxTokens":64}'
  c w9 bg_wait "{\"for\":\"swap\",\"after\":$SWAPS7,\"timeout\":240}" 260
  c st8 bg_state
  ck "$EV/$KEY-w9.json" 'r["reached"]' "the build was swapped after the real barge-in"
  c w10 bg_wait '{"for":"prewarm","timeout":120}' 140
  ENT8="$(j st8 'r["lastSwap"]["entries"]')"
  c st8b bg_state
  ck "$EV/$KEY-st8b.json" 'r["idle"]["stops"].get("barge-in",0)>=1' "the job was stopped by the confirmed barge-in"
  python3 -I - "$EV/$KEY-sb2.json" "$EV/$KEY-st8b.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
sb,st=ld(sys.argv[1]),ld(sys.argv[2])
s=st["idle"]["stopStates"].get("barge-in",{})
rate=sb["background"]["readTokensPerSecond"]; rec=sb["recordingMs"]
left=s.get("total",0)-s.get("done",0)
print(("PASS " if s.get("job")=="build-read" and left>0 else "FAIL ")+"when the barge-in was confirmed the job was still running with cells left to read (%s of %s read)"%(s.get("done"),s.get("total")))
need=s.get("total",0)/rate*1000 if rate else 0
print(("PASS " if need>rec else "FAIL ")+"by construction the build outlasts the recording: %d cells at the measured %.0f cells/s take %.0f ms, the recording %.0f ms"%(s.get("total",0),rate or 0,need,rec))
sys.exit(0 if s.get("job")=="build-read" and left>0 and need>rec else 1)
PY
  $D cmd wait_turn '{"timeout":120}' 140 >/dev/null 2>&1
  turn t7 "Tell me a small thing about the number six, in one short sentence."
  c st9 bg_state; c lp last_prompt
  ck "$EV/$KEY-st9.json" 'r["lastPrefix"]["reused"]>=int("'"$ENT8"'")-1' "the swapped prompt equals the canonical render of the cut reply: the next turn reused all $ENT8 tokens of it"
  ck "$EV/$KEY-lp.json" '"stop wait tell me about the" in r["lastPrompt"].lower()' "the prompt carries the words that cut the reply"
  $D cmd toggle_listening >/dev/null
fi

# 6. A memory warning mid-job, mid-conversation, and background and return: the next turn answers and stays in the window; no raw-window rebuild.
c w11 bg_wait '{"for":"prewarm","timeout":120}' 140
c sb3 side_build '{"leaving":1}' 30
if [ $INPLACE = 0 ]; then c w12 bg_wait '{"for":"build","timeout":60}' 80; fi
c warn lifecycle_probe '{"op":"warning"}'
turn t8 "Tell me a small thing about the number seven, in one short sentence."
c st10 bg_state
ck "$EV/$KEY-t8.json" 'len(r["reply"])>0' "a memory warning mid-job and mid-conversation: the next turn answered"
ck "$EV/$KEY-st10.json" 'r["lastPrefix"]["total"]<=r["nCtx"] and r["memoryWarnings"]>=1' "the turn stayed inside the window ($(j st10 'r["lastPrefix"]["total"]') of $NCTX)"
c w13 bg_wait '{"for":"idle","timeout":120}' 140
$D cmd side_build_cancel >/dev/null 2>&1
c st11 bg_state; READ11="$(j st11 'r["jobs"]["build-read"]["tokensRead"]')"
c bg lifecycle_probe '{"op":"background"}'
c fg lifecycle_probe '{"op":"foreground"}' 60
$D cmd wait_ready '{"timeout":120}' 140 >/dev/null 2>&1
turn t9 "Tell me a small thing about the number eight, in one short sentence."
c st12 bg_state
ck "$EV/$KEY-t9.json" 'len(r["reply"])>0' "background and return: the next turn answered"
c bud2 budget_state
ck "$EV/$KEY-st12.json" 'r["lastPrefix"]["total"]<=r["nCtx"] and r["jobs"]["build-read"]["tokensRead"]==int("'"$READ11"'")' "after the lost sequence no rebuild job read the window"
python3 -I - "$EV/$KEY-st12.json" "$EV/$KEY-bud2.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,b=ld(sys.argv[1]),ld(sys.argv[2])
ok=st["lastPrefix"]["total"]<=st["nCtx"]-b["R"]
print(("PASS " if ok else "FAIL ")+"with no notes (Auto-compact off) the first turn after the lost sequence takes the fitter's cut: its prompt (%d) is inside the window less the reply reserve (%d - %d), as on main"%(st["lastPrefix"]["total"],st["nCtx"],b["R"]))
sys.exit(0 if ok else 1)
PY
turn t10 "And a small thing about the number nine, in one short sentence."
c st13 bg_state
ck "$EV/$KEY-st13.json" 'r["lastPrefix"]["reused"]>0.5*r["lastPrefix"]["total"]' "the turn after it read only its new message and the history in use regrows by turns (reused $(j st13 'r["lastPrefix"]["reused"]') of $(j st13 'r["lastPrefix"]["total"]'))"

fi

if [ $SECTION = spoken ]; then
# 7. Spoken turns: first token and first audio reached, audio underruns, and the turn that interrupts a build.
Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence." "What about the number four, in one short sentence?" "And the number five, in one short sentence.")
for i in 0 1 2 3 4; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/c02-q$i.aiff)" --destination Documents/c02-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done
$D cmd reset_chat >/dev/null
c bgseed3 bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60}"
c sp0 bg_turn '{"audio":"c02-q0.aiff","limitS":120}' 140   # a warm-up turn
for i in 1 2 3; do c sp$i bg_turn "{\"audio\":\"c02-q$i.aiff\",\"limitS\":120}" 140; c w-sp$i bg_wait '{"for":"prewarm","timeout":120}' 140; done
c sb4 side_build '{"leaving":1}' 30
if [ $INPLACE = 0 ]; then c w14 bg_wait '{"for":"build","timeout":60}' 80; fi
c sp4 bg_turn '{"audio":"c02-q4.aiff","limitS":120}' 140
python3 -I - "$EV" "$KEY" "$BASEKEY" "$NCTX" <<'PY' || fail=1
import json,sys
ev,key,base,nctx=sys.argv[1:5]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{key}-{n}.json")))
turns=[ld(f"sp{i}") for i in (1,2,3)]; extra=ld("sp4")
cal=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(base,{})
b=cal.get("baselineOverride") if cal.get("baselineOverride",{}).get("nCtx")==int(nctx) else cal.get("baseline")
def p50(v): v=sorted(v); return v[len(v)//2]
ok=True
def gate(name,c,detail=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+name+(" "+detail if detail else ""))
gate("normal spoken turns reached first audio",all(t["firstAudioMs"]>0 and t["firstTokenMs"]>0 for t in turns),"; ".join("%.0f/%.0f ms"%(t["firstTokenMs"],t["firstAudioMs"]) for t in turns))
gate("no audio underruns on the turns (AU03: none inside a sentence)",all(t["underruns"]==0 for t in turns+[extra]),"%s"%[t["underruns"] for t in turns+[extra]])
gate("every spoken turn starts within the fixed limit of AU03 (first audio within 4000 ms)",all(t["firstAudioMs"]<=4000 for t in turns+[extra]),"%s ms"%[round(t["firstAudioMs"]) for t in turns+[extra]])
normal=p50([t["firstTokenMs"] for t in turns])
stop=(b or {}).get("stopLatencyMs")
print("REPORT the turn that interrupted the build: first token %.0f ms (%.0f ms over a normal turn), job stops %s, measured stop latency of a chunk %s ms"%(extra["firstTokenMs"],extra["firstTokenMs"]-normal,extra["stops"],stop))
json.dump({"normal":turns,"interrupting":extra},open(f"{ev}/{key}-spoken.json","w"),indent=1)
sys.exit(0 if ok else 1)
PY
fi
exit $fail
