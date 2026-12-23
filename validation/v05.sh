#!/usr/bin/env bash
# V05 on-device validation: continuous frames ("video"). (1) frame-rate test: intervals 5000/2000/1000/500/200/100 ms, 10 s each with the real sensor
# while listening -> captured/encoded/dropped per second + encode ms, then one turn per interval -> frames delivered + ttft; the
# smallest interval with no drops is the default written into the spec. (2) conversation: red then blue fixture frames, "what changed in
# front of you?" -> frames >= 2 and a reply naming red and blue. (3) speech: one long reply spoken while capture runs -> inter-segment gap
# pause p95 <= 150 ms and no underrun (from the player's own pauses). The script never edits sources (that would change fingerprints mid-run): the measured default interval and the
# spec table are written to V05-rates.json (device) and applied to CameraSettings.defaultIntervalMs / spec 4H afterwards. Evidence -> docs/ai/evidence/V05/ (V05/sim/ with VOLOCAL_TARGET=sim: development proof, CPU rates, fixture frames).
# covers: Volocal/Vision Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/SpeechPriority.swift Volocal/LLM/LocalLlamaProvider.swift
# covers: Volocal/Audio/SharedAudioEngine.swift Volocal/STT/STTManager.swift Volocal/Debug/HarnessCommandsCamera.swift Volocal/Settings/CameraSettingsView.swift Volocal/App/SettingsStore.swift
# serial-audio
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
SIM=0; [ "${VOLOCAL_TARGET:-device}" = sim ] && SIM=1
EV="$ROOT/docs/ai/evidence/V05"; [ $SIM = 1 ] && EV="$EV/sim"
mkdir -p "$EV"
MMPROJ=mmproj-Qwen_Qwen3.5-2B-f16.gguf
MMPROJ_LOCAL="${VOLOCAL_MMPROJ:-$HOME/.cache/volocal-mac/$MMPROJ}"
MODEL=Qwen_Qwen3.5-2B-Q4_K_S.gguf
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
a=lambda t: (t or "").lower()
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
# turn <name> <text> <reply file>: a full pipeline turn on the device; in the Simulator (no speech models) the same frames through the LLM (frame_turn).
turn() {
  if [ $SIM = 1 ]; then $D cmd frame_turn "{\"text\":\"$2\",\"maxTokens\":40}" 400 > "$EV/$3.json" 2>&1 || { echo "FAIL turn $1"; fail=1; }
  else
    local aiff; aiff="$(scripts/make-utterance.sh "$2" --gap-ms 300 --out "build/utterances/v05-$1.aiff")"
    $D push "$aiff" "Documents/$(basename "$aiff")" > /dev/null || { echo "FAIL push $1"; fail=1; }
    c "$1" inject_audio "{\"path\":\"$(basename "$aiff")\"}" 120
    $D cmd wait_turn '{"timeout":300}' 320 > "$EV/$3.json" 2>&1 || { echo "FAIL turn $1"; fail=1; }
  fi
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
if [ $SIM = 1 ]; then
  D_DATA="$(xcrun simctl get_app_container "$(scripts/sim.sh udid)" com.threadedstack.volocal data)"
  [ -f "$D_DATA/Documents/models/$MODEL" ] || { mkdir -p "$D_DATA/Documents/models"; cp "${VOLOCAL_MODEL:-$HOME/.cache/volocal-mac/$MODEL}" "$D_DATA/Documents/models/$MODEL"; }
  c 00-ready llm_swap '{"models":["default"]}' 180
else
  c 00-ready wait_ready '{"timeout":240}' 260
fi
for f in red-circle blue-square; do $D put "VolocalTests/Resources/vision/$f.png" "Documents/harness/vision/$f.png" > /dev/null; done
if ! $D cmd vision_load "{\"on\":true,\"path\":\"models/$MMPROJ\"}" 120 > "$EV/01-vision.json" 2>&1; then
  $D put "$MMPROJ_LOCAL" "Documents/models/$MMPROJ" > /dev/null
  c 01-vision vision_load "{\"on\":true,\"path\":\"models/$MMPROJ\"}" 120
fi
ck "$EV/01-vision.json" 'r["loaded"]' "projector loaded"
c 02-llm-local set_llm_mode '{"mode":"localOnly"}'
c 03-camera-off camera '{"mode":"off"}'
c 03-thermal set_thermal '{"state":"clear"}'   # the thermal policy follows the phone's real state

SHIPPED=$(sed -n 's/.*static let defaultIntervalMs = \([0-9]*\).*/\1/p' Volocal/App/SettingsStore.swift)
FORCE='"force":true,'
# --- 1. frame-rate test (real sensor; fixture frames in the Simulator)
if [ $SIM = 1 ]; then c 10-source camera_source '{"files":["red-circle.png","blue-square.png"],"cycleMs":2000}'; SRC=fixture
else c 10-source camera_source '{}'; c 10-perm camera_permission '{}'; SRC=sensor; fi
c 05-continuous camera "{${FORCE}\"mode\":\"continuous\",\"intervalMs\":100}" 240
c 06-ctx frame_stats '{"seconds":1}' 10
# The context is the model's computed size, decided once at load (min of its trained length and what fits in memory; the user's own value
# for the model when set), and continuous mode does not change it.
if [ $SIM = 0 ]; then
  $D logs app > /dev/null 2>&1
  python3 -I - "$EV/06-ctx.json" build/evidence/app.log <<'PY' || fail=1
import json,re,sys
r=json.load(open(sys.argv[1])); r=r.get("result",r)
loads=re.findall(r"\[llm\.local\] n_ctx=(\d+) automatic=(\d+) trained=(\d+)", open(sys.argv[2],errors="replace").read())
n,auto,trained=map(int,loads[-1]) if loads else (0,0,0)
ok=bool(loads) and r["contextTokens"]==n and n>0 and (n==min(trained,auto) or (auto==0 and n<=trained))
print(("PASS " if ok else "FAIL ")+"context equals the model's computed size: n_ctx %s, automatic %s, trained %s (loaded %s)"%(n,auto,trained,r["contextTokens"])); sys.exit(0 if ok else 1)
PY
fi
# Per interval: the rate over 10 s, then one short turn (reset_chat first, so ttft does not grow with the conversation) from the full window.
for ms in 5000 2000 1000 500 200 100; do
  c "20-set-$ms" camera "{${FORCE}\"mode\":\"continuous\",\"intervalMs\":$ms}" 240
  sleep 2
  c "21-rate-$ms" frame_stats '{"seconds":6}' 40
  ck "$EV/21-rate-$ms.json" 'r["captured"]>0 and r["encoded"]>0 and r["failed"]==0' "interval $ms ms: frames captured and encoded"
  [ "$ms" = 5000 ] && continue   # the lightest row is the reference for "sustained": rate only
  c "22-reset-$ms" reset_chat '{}'
  turn "22-turn-$ms" "In one word, what color do you see in front of you?" 23-reply-$ms
  c "24-turnstats-$ms" frame_stats '{"seconds":1}' 10
  ck "$EV/24-turnstats-$ms.json" 'r["lastTurnFrames"]>=1 and r["lastTurnTtftMs"]>0' "interval $ms ms: turn carried frames, ttft recorded"
  # The turn came through inject_audio (real partials): the pre-decode started, and the turn restored a checkpoint that covers the
  # history and the frames (not just the system prompt).
  [ $SIM = 1 ] || ck "$EV/24-turnstats-$ms.json" 'r["lastTurnFrames"]<3 or (r["preDecodeCount"]>=1 and r["lastTurnPrefixMode"]=="checkpoint" and r["lastTurnReused"]>=350 and r["lastTurnPinMode"] in ("same","newestSwapped"))' "interval $ms ms: pre-decode ran and the turn reused it (pin $(python3 -I -c "import json;r=json.load(open('$EV/24-turnstats-$ms.json'))['result'];print(r.get('lastTurnPinMode'),r.get('lastTurnReused'),'of',r.get('lastTurnPrefillTokens'),'wait',round(r.get('preDecodeWaitMs',0)))" 2>/dev/null))"
done
python3 -I - "$EV" "$SRC" <<'PY' || fail=1
import json,sys,re
ev,src=sys.argv[1],sys.argv[2]
rows=[]
for ms in (5000,2000,1000,500,200,100):
    r=json.load(open(f"{ev}/21-rate-{ms}.json")); r=r.get("result",r)
    try: t=json.load(open(f"{ev}/24-turnstats-{ms}.json")); t=t.get("result",t)
    except FileNotFoundError: t={"lastTurnFrames":None,"lastTurnTokens":None,"lastTurnTtftMs":0}
    rows.append({"intervalMs":ms,"captureFps":round(r["capturedPerSec"],2),"encodedFps":round(r["encodedPerSec"],2),"dropsPerSec":round(r["droppedPerSec"],2),
                 "encodeMsMean":round(r["encodeMsMean"]),"encodeMsP50":round(r["encodeMsP50"]),"encodeMsP95":round(r["encodeMsP95"]),"turnFrames":t["lastTurnFrames"],"turnTokens":t.get("lastTurnTokens"),"ttftMs":round(t["lastTurnTtftMs"]),"preDecodeWaitMs":round(t.get("preDecodeWaitMs",0)),"perceivedMs":round(t["lastTurnTtftMs"]+t.get("preDecodeWaitMs",0)),"reused":t.get("lastTurnReused"),"pin":t.get("lastTurnPinMode")})
base=rows[0]["encodeMsP50"]
bad=[]
nodrop=[x for x in rows if x["dropsPerSec"]==0]
best=min(nodrop,key=lambda x:x["intervalMs"]) if nodrop else max(rows,key=lambda x:(x["encodedFps"],-x["dropsPerSec"]))
for x in rows:
    # saturation: the encoder is never idle while frames wait: it encodes at least 0.7 of min(what the sensor delivers, what one
    # encode at its own measured speed allows). The OS slows the GPU
    # the harder it is driven, so the encode time is each row's own mean (slow outliers are part of the busy time).
    expect=min(x["captureFps"],1000.0/max(x["encodeMsMean"],1))
    if x["encodedFps"] < 0.7*expect: bad.append(f"{x['intervalMs']} ms: encoded {x['encodedFps']} fps < 0.7*{expect:.2f}")
# the default must be sustained: no drops and an encode no slower than 2x the lightest-load encode
if best["dropsPerSec"]>0 or best["encodeMsP50"] > 2*base: bad.append(f"default {best['intervalMs']} ms is not sustained: drops {best['dropsPerSec']}/s, encode p50 {best['encodeMsP50']} ms vs {base} ms at the lightest interval ({rows[0]['intervalMs']} ms)")
doc={"source":src,"rows":rows,"defaultIntervalMs":best["intervalMs"],"defaultReason":"smallest interval with no drops" if nodrop else "no interval without drops: highest encoded fps","saturationFailures":bad}
json.dump(doc,open(f"{ev}/V05-rates.json","w"),indent=1)
print("rates:",json.dumps(doc))
# The saturation check is enforced on the iPhone (real sensor, Metal encoder). Simulator rates are CPU numbers on a shared Mac
# (other lanes' simulators oversubscribe the cores and the encoder's spinning threads collapse), so there they are reported only.
for b in bad: print(("FAIL" if src=="sensor" else "WARN (Simulator CPU, shared host, not a device number)")+" rate collapse:",b)
if src=="sensor":
    t="| interval ms | capture fps | encoded fps | drops/s | encode ms p50 | encode ms p95 | frames/turn | ttft ms |\n|---|---|---|---|---|---|---|---|\n"
    t+="\n".join(f"| {x['intervalMs']} | {x['captureFps']} | {x['encodedFps']} | {x['dropsPerSec']} | {x['encodeMsP50']} | {x['encodeMsP95']} | {x['turnFrames']} | {x['ttftMs']} |" for x in rows)
    t+=f"\n\nDefault interval: {doc['defaultIntervalMs']} ms ({doc['defaultReason']})."
    doc["table"]=t
    json.dump(doc,open(f"{ev}/V05-rates.json","w"),indent=1)
sys.exit(1 if bad and src=='sensor' else 0)
PY
CHOSEN=$(python3 -I -c "import json;print(json.load(open('$EV/V05-rates.json'))['defaultIntervalMs'] or 1000)")
# The shipped default is the measured one: CameraSettings.defaultIntervalMs (SettingsStore.swift) must equal it.
if [ "$SHIPPED" = "$CHOSEN" ]; then echo "PASS shipped default interval $SHIPPED ms = measured"; else echo "FAIL shipped default interval $SHIPPED ms != measured $CHOSEN ms (set CameraSettings.defaultIntervalMs from docs/ai/evidence/V05/V05-rates.json)"; fail=1; fi

# --- 3. speech while capture runs (real audio: device only), right after the rate test, with capture at the shipped interval.
if [ $SIM = 0 ]; then
  c 40-source camera_source '{}'
  c 40-set camera "{${FORCE}\"mode\":\"continuous\",\"intervalMs\":$SHIPPED}" 240
  sleep 3
  c 41-speech tts_capture '{"llm":"Tell me a story about a lighthouse keeper in exactly five sentences, each at least twelve words long."}' 300
  cp "$EV/41-speech.json" "$EV/V05-tts.json"
  python3 -I - "$EV/V05-tts.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
# Real silences the listener hears, measured at the player (SharedAudioEngine): every pause between sentences and every dropout
# inside one. `underruns` = the player ran dry inside a sentence.
g=sorted(r.get("pausesMs",[])); p95=g[min(len(g)-1,int(len(g)*0.95))] if g else 0
ok=r["chunks"]>0 and r["audioS"]>=10 and r["underruns"]==0 and p95<=150
print(("PASS" if ok else "FAIL"),"speech while capturing: %d pauses %s ms, inter-segment pause p95 %.0f ms (<=150), underruns %s (==0), worst %.0f ms, audio %.1f s"%(len(g),[round(x) for x in g],p95,r["underruns"],r["worstPauseMs"],r["audioS"])); sys.exit(0 if ok else 1)
PY
  # First audio: a camera turn starts speaking within its time to first token + 4 s; a reply with no
  # camera frames (au03's short reply) within au03's 4 s.
  c 41b-reset reset_chat '{}'   # a short reply: the long story must not sit in the history it is measured on
  c 42-short-cam tts_capture '{"llm":"Say hello in one short sentence."}' 300
  c 42-short-cam-stats frame_stats '{"seconds":1}' 10
  python3 -I - "$EV/42-short-cam.json" "$EV/42-short-cam-stats.json" <<'PY2' || fail=1
import json,sys
r=json.load(open(sys.argv[1])); r=r.get("result",r); st=json.load(open(sys.argv[2])); st=st.get("result",st)
ttft=st["lastTurnTtftMs"]; fa=r["firstAudioMs"]
print(("PASS" if fa<=ttft+4000 else "FAIL"),"camera turn: first audio %.0f ms <= ttft %.0f + 4000 (thermal %s, frames %s)"%(fa,ttft,st["thermal"],st.get("lastTurnFrames"))); sys.exit(0 if fa<=ttft+4000 else 1)
PY2
fi


# --- 2. conversation: red then blue
# the colour changes every 1.5 intervals (never a divisor of the interval, or every sample would land on the same colour)
c 30-source camera_source "{\"files\":[\"red-circle.png\",\"blue-square.png\"],\"cycleMs\":$((CHOSEN * 3 / 2))}"
c 31-reset reset_chat '{}'
c 32-set camera "{${FORCE}\"mode\":\"continuous\",\"intervalMs\":$CHOSEN}" 240
sleep 8   # the 10 s window holds only fixture frames (the sensor frames of the speech step have aged out)
turn 33-turn "What changed in front of you? Name the colors." V05-turn
c 34-stats frame_stats '{"seconds":1}' 10
ck "$EV/34-stats.json" 'r["lastTurnFrames"]>=2' "turn carried >= 2 frames"
ck "$EV/V05-turn.json" '"red" in a(str(r)) and "blue" in a(str(r))' "reply names red and blue"
$D logs app > /dev/null 2>&1; grep -h "\[vision\] turn frames" build/evidence/app.log > "$EV/V05-turn-log.txt" 2>/dev/null || true

# --- 4. first audio with no camera, on the same phone (au03's bound): last, because turning the camera off reloads the model at its own context
if [ $SIM = 0 ]; then
  c 43-camoff camera '{"force":true,"mode":"off"}' 240
  sleep 2
  c 43-warm tts_capture '{"llm":"Say hi."}' 300   # the first turn after the model reload re-reads its prompt: not what is bounded
  c 44-short-off tts_capture '{"llm":"Say hello in one short sentence."}' 300
  c 44-short-off-stats frame_stats '{"seconds":1}' 10
  python3 -I - "$EV/44-short-off.json" "$EV/44-short-off-stats.json" <<'PY3' || fail=1
import json,sys
r=json.load(open(sys.argv[1])); r=r.get("result",r); st=json.load(open(sys.argv[2])); st=st.get("result",st)
fa=r["firstAudioMs"]
print(("PASS" if fa<=4000 else "FAIL"),"no camera: first audio %.0f ms <= 4000 (au03's bound, thermal %s)"%(fa,st["thermal"])); sys.exit(0 if fa<=4000 else 1)
PY3
fi
c 99-off camera '{"mode":"off"}'
[ $fail = 0 ] && echo "V05 PASS" || echo "V05 FAIL"
exit $fail
