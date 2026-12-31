#!/usr/bin/env bash
# covers: Volocal/Vision/VisionContext.swift Volocal/Vision/KVEntry.swift Volocal/Vision/VisionImage.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/LocalLlamaProvider.swift
# covers: Volocal/LLM/ChatTemplates.swift Volocal/LLM/GGUFTemplateRenderer.swift Volocal/LLM/PromptFitter.swift Volocal/LLM/LLMBackend.swift Volocal/Debug/HarnessCommandsVision.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift
# serial-audio
# V02 on-device: the projector loads after the LLM and frees back (footprint within 50 MB of the start); at temperature 0
# red-circle.png -> "red" + "circle", stop-text.png -> "STOP", blue-square.png -> "blue"; a text-only follow-up "and what
# shape?" about the image answers "circle"; turn 2 through checkpoint reuse equals turn 2 after a full re-prefill; and the
# same two turns through the real pipeline (attach_image + inject_transcript). Evidence -> docs/ai/evidence/V02/.
# VOLOCAL_TARGET=sim runs everything but the pipeline turns in the Simulator (development proof, evidence under V02/sim/).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
D=scripts/device.sh
SIM=0; [ "${VOLOCAL_TARGET:-device}" = sim ] && SIM=1
EV=docs/ai/evidence/V02; [ $SIM = 1 ] && EV=$EV/sim
mkdir -p "$EV"
MMPROJ=mmproj-Qwen_Qwen3.5-2B-f16.gguf
MMPROJ_SHA=044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36
MMPROJ_LOCAL="${VOLOCAL_MMPROJ:-$HOME/.cache/volocal-mac/$MMPROJ}"
MODEL=volocal-v5-Q4_K_S.gguf
PROJ_REL="models/hf/bartowski/Qwen_Qwen3.5-2B-GGUF/$MMPROJ"   # where V01's in-app download puts it
fail() { echo "FAIL: $*" >&2; exit 1; }
# expect <file> <python expr over r (= result)> <description>
expect() { python3 -I - "$1" "$2" "$3" <<'PY' || fail "$3 ($2 in $1)"
import json,sys
doc=json.load(open(sys.argv[1])); r=doc.get("result")
a=lambda t: (t or "").lower()
assert eval(sys.argv[2]), doc
print("ok:", sys.argv[3])
PY
}

$D deploy > "$EV/deploy.log" 2>&1
if [ $SIM = 1 ]; then
  # The Simulator has no boot-time model: put the default model there and load it through the harness.
  D_DATA="$(xcrun simctl get_app_container "$(scripts/sim.sh udid)" com.threadedstack.volocal data)"
  [ -f "$D_DATA/Documents/models/$MODEL" ] || { mkdir -p "$D_DATA/Documents/models"; cp "${VOLOCAL_MODEL:-$HOME/.cache/volocal-mac/$MODEL}" "$D_DATA/Documents/models/$MODEL"; }
  $D cmd llm_swap '{"models":["default"]}' 180 > "$EV/00-ready.json"
else
  $D cmd wait_ready '{"timeout":150}' 170 > "$EV/00-ready.json"
fi

# --- fixtures and projector (V01's download supplies the projector in the app; the check pushes it when absent)
for f in red-circle stop-text blue-square; do $D put "VolocalTests/Resources/vision/$f.png" "Documents/harness/vision/$f.png" > /dev/null; done
if ! $D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/V02-load.json" 2>&1; then
  PROJ_REL="models/$MMPROJ"
  [ -f "$MMPROJ_LOCAL" ] || { curl -fL --retry 3 -o "$MMPROJ_LOCAL" "https://huggingface.co/bartowski/Qwen_Qwen3.5-2B-GGUF/resolve/main/$MMPROJ"; }
  [ "$(shasum -a 256 "$MMPROJ_LOCAL" | cut -d' ' -f1)" = "$MMPROJ_SHA" ] || fail "projector sha256 mismatch"
  $D put "$MMPROJ_LOCAL" "Documents/models/$MMPROJ" > /dev/null
fi

# --- load / free: footprint. The baseline is the settled footprint with no projector AFTER one text turn, so the LLM's own
# first-turn buffers and checkpoints are already resident and only the projector is measured.
$D cmd llm_conversation '{"prompts":["Say hi."],"reuse":true,"maxTokens":8,"greedy":true}' 240 > "$EV/V02-warm.json"
$D cmd vision_load '{"on":false}' > "$EV/V02-memory-before.json"
$D cmd vision_load "{\"on\":true,\"path\":\"$PROJ_REL\"}" 120 > "$EV/V02-load.json"
expect "$EV/V02-load.json" 'r["loaded"] and r["mrope"] and r["loadMs"]>0 and r["loadFootprintDeltaMB"]>0' "projector loaded after the LLM (mtmd, M-RoPE)"
cp "$EV/V02-load.json" "$EV/V02-memory-loaded.json"

# --- describe, temperature 0
$D cmd vision_describe '{"path":"red-circle.png","prompt":"What color and shape is the main object?"}' 240 > "$EV/V02-describe-red.json"
expect "$EV/V02-describe-red.json" '"red" in a(r["answer"]) and "circle" in a(r["answer"]) and r["turns"][0]["imageTokens"]>0 and r["vision"]["encodeCount"]>=1' "red-circle.png -> red + circle"
# the first 512 px encode's footprint growth: the number V01's MemoryEstimator fit constant (VisionFit.encoderBufferBytes) is set from
python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
r=json.load(open(f"{ev}/V02-describe-red.json"))["result"]
v=r["vision"]
out={"firstEncodeFootprintDeltaMB":v["firstEncodeFootprintDeltaMB"],"encodeTokens":v["lastEncodeTokens"],"imageSide":max(r["width"],r["height"]),
     "constantNowBytes":v["encoderBufferBytesConstant"],"peakMB":r["peakMB"],"ceilingMB":r["ceilingMB"],"peakPctOfCeiling":r["peakPctOfCeiling"],
     "loadFootprintDeltaMB":v["loadFootprintDeltaMB"]}
json.dump(out,open(f"{ev}/V02-encode-footprint.json","w"),indent=1); print("encode footprint:",out)
PY
# peak footprint (STT + TTS + LLM + projector all resident on the phone) stays under 85% of the ceiling; reported in the Simulator
if [ $SIM = 0 ]; then
  python3 -I - "$EV/V02-encode-footprint.json" <<'PY' || fail "peak footprint with STT+TTS+LLM+projector is not under 85% of the ceiling"
import json,sys
o=json.load(open(sys.argv[1])); assert o["ceilingMB"]>0 and o["peakPctOfCeiling"]<85, o
print("ok: peak", o["peakMB"], "MB =", o["peakPctOfCeiling"], "% of the ceiling")
PY
fi
$D cmd vision_describe '{"path":"stop-text.png","prompt":"What does the text in the image say?"}' 240 > "$EV/V02-describe-stop.json"
expect "$EV/V02-describe-stop.json" '"stop" in a(r["answer"])' "stop-text.png -> STOP"
$D cmd vision_describe '{"path":"blue-square.png","prompt":"What color is the shape?"}' 240 > "$EV/V02-describe-blue.json"
expect "$EV/V02-describe-blue.json" '"blue" in a(r["answer"])' "blue-square.png -> blue"
python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
out={k:json.load(open(f"{ev}/V02-describe-{k}.json"))["result"] for k in ("red","stop","blue")}
json.dump(out,open(f"{ev}/V02-describe.json","w"),indent=1)
PY
rm -f "$EV"/V02-describe-red.json "$EV"/V02-describe-stop.json "$EV"/V02-describe-blue.json

# --- two turns: image + question, then text only "and what shape?" (the image stays the newest image set)
$D cmd vision_describe '{"path":"red-circle.png","prompt":"What color is it?","followups":["And what shape?"]}' 300 > "$EV/V02-followup.json"
expect "$EV/V02-followup.json" '"red" in a(r["turns"][0]["answer"]) and "circle" in a(r["turns"][1]["answer"])' "turn 1 red, text-only turn 2 -> circle"

# --- checkpoint / seq_rm reuse equals a full re-prefill at temperature 0
$D cmd vision_parity '{"path":"red-circle.png","prompt":"What color is it?","followup":"And what shape?"}' 400 > "$EV/V02-parity.json"
expect "$EV/V02-parity.json" 'r["identical"] and r["turn2Mode"]==("checkpoint" if r["recurrent"] else "seq_rm") and r["turn2Reused"]>0' "turn 2 reuse (checkpoint on a recurrent model, seq_rm otherwise) == full re-prefill"

# --- three turns, a different image each: the system checkpoint (which ends before any image) restores every turn
$D cmd vision_session '{"turns":[{"text":"What color is the shape?","image":"red-circle.png"},{"text":"And now what color is the shape?","image":"blue-square.png"},{"text":"What does the text say?","image":"stop-text.png"}]}' 600 > "$EV/V02-session.json"
expect "$EV/V02-session.json" 'r["identical"] and [a(t["answer"]) for t in r["reuse"]][0].count("red")>0 and "blue" in a(r["reuse"][1]["answer"]) and "stop" in a(r["reuse"][2]["answer"])' "3 turns, 3 images: right answers, reuse == full re-prefill"
expect "$EV/V02-session.json" 'all(t["mode"]==("checkpoint" if r["recurrent"] else "seq_rm") for t in r["reuse"][1:]) and all(t["reused"]>0 for t in r["reuse"][1:])' "turns 2 and 3 restore saved state although their image changed"

# --- the same two turns through the real pipeline (device: the speech models are resident)
if [ $SIM = 0 ]; then
  $D cmd reset_chat > /dev/null
  $D cmd attach_image '{"path":"red-circle.png"}' > /dev/null
  $D cmd inject_transcript '{"text":"What color is the shape in this picture?"}' > /dev/null
  $D cmd wait_turn '{"timeout":120}' 140 > "$EV/V02-pipeline-turn1.json" || fail "pipeline turn 1 did not finish"
  expect "$EV/V02-pipeline-turn1.json" '"red" in a(r)' "pipeline turn 1 (attach_image) mentions red"
  $D cmd inject_transcript '{"text":"And what shape is it?"}' > /dev/null
  $D cmd wait_turn '{"timeout":120}' 140 > "$EV/V02-pipeline-turn2.json" || fail "pipeline turn 2 did not finish"
  expect "$EV/V02-pipeline-turn2.json" '"circle" in a(r)' "pipeline turn 2 (text only) -> circle"
fi

# --- free the projector: the footprint returns to where it started (within 50 MB)
$D cmd vision_load '{"on":false}' > "$EV/V02-unload.json"
expect "$EV/V02-unload.json" 'not r["loaded"]' "projector freed"
# The same kind of turn as before the baseline is run again, so the rolling checkpoints the image turns left do not count as the projector's footprint.
$D cmd llm_conversation '{"prompts":["Say hi."],"reuse":true,"maxTokens":8,"greedy":true}' 240 > "$EV/V02-warm-after.json"
$D cmd vision_load '{"on":false}' > "$EV/V02-memory-after.json"
python3 -I - "$EV" <<'PY' || fail "footprint after free is not within 50 MB of the start"
import json,sys
ev=sys.argv[1]
b=json.load(open(f"{ev}/V02-memory-before.json"))["result"]["settledFootprintMB"]
l=json.load(open(f"{ev}/V02-memory-loaded.json"))["result"]["settledFootprintMB"]
a=json.load(open(f"{ev}/V02-memory-after.json"))["result"]["settledFootprintMB"]
print(f"footprint MB: before={b} loaded={l} after={a}")
assert l>b, "the projector adds footprint"
assert abs(a-b)<=50, (b,a)
PY

# --- logs
$D logpull v02 > /dev/null 2>&1 || true
grep -hE "\[vision\] (load|encode|prompt|freed)|\[llm.prefix\] (mode|snapshot)|\[llm.prefill\] chunks" build/evidence/v02/*.log > "$EV/V02-log-excerpt.txt" || true
grep -q "\[vision\] load ms=.* footprint_delta_mb=" "$EV/V02-log-excerpt.txt" || fail "no [vision] load log"
grep -q "\[vision\] encode ms=.* tokens=.* footprint_delta_mb=" "$EV/V02-log-excerpt.txt" || fail "no [vision] encode log"
grep -q "\[vision\] prompt tokens=[0-9]*+[0-9]*" "$EV/V02-log-excerpt.txt" || fail "no [vision] prompt log"
grep -q "mode=checkpoint\|mode=seq_rm" "$EV/V02-log-excerpt.txt" || fail "no state-reuse prefill in the log"
grep -q "snapshot kind=system" "$EV/V02-log-excerpt.txt" || fail "no system checkpoint in the log"
echo "V02 OK"
