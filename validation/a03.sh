#!/usr/bin/env bash
# A03 on-device validation: the assistant never hears itself. A full-length reply played through the phone's own speaker at the
# loudness stage's level, mic live, AEC on, yields no user turn, no barge-in and no self-interrupt; and a real injected voice
# still barges in on a reply of that level.
# covers: Volocal/Audio/ResidualEchoSuppressor.swift Volocal/Audio/LoudnessStage.swift Volocal/Audio/SharedAudioEngine.swift
# covers: Volocal/Audio/AudioLevels.swift Volocal/Audio/BargeGate.swift Volocal/Pipeline/VoicePipeline.swift Volocal/STT/STTManager.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the app deployed with models downloaded.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${A03_EVIDENCE:-$ROOT/docs/ai/evidence/A03}"; mkdir -p "$OUT"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail=0
LONG='Tell me a long story about a lighthouse keeper and a storm. Use at least twelve sentences of about fifteen words each, and keep going until the storm has passed.'
pstate() { local n; for n in 1 2 3 4 5 6 7 8 9 10; do $D cmd state > "$1" 2>/dev/null; grep -q '"barge"' "$1" && return 0; sleep 3; done; echo "FAIL state read: $1"; fail=1; return 1; }
trap '$D cmd set_sampling "{\"reset\":true}" >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1' EXIT

$D deploy >/dev/null || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":300}' 310 > "$OUT/wait_ready.json" 2>&1 || { echo "FAIL wait_ready"; exit 1; }
$D cmd reset_chat >/dev/null
$D cmd set_aec '{"enabled":true}' >/dev/null
$D cmd set_sampling '{"reset":true}' >/dev/null
$D cmd set_sampling '{"temperature":0,"seed":7,"maxTokens":800,"penaltyRepeat":1.15}' >/dev/null

echo "== the phone's own full-length reply into its own live mic: no turn, no barge-in"
pstate "$OUT/state-before-reply.json"
$D cmd toggle_listening >/dev/null; sleep 1
$D cmd inject_transcript "{\"text\":\"$LONG\"}" >/dev/null
$D cmd wait_turn '{"timeout":200}' 210 > "$OUT/wait_turn-reply.json" 2>&1
pstate "$OUT/state-after-reply.json"
python3 - "$OUT/state-before-reply.json" "$OUT/state-after-reply.json" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a)["barge"]; b=json.load(open(sys.argv[2])); b=b.get("result",b)
bb=b["barge"]; last=b["pipeline"]["lastAssistant"]; users=[m["text"] for m in b["pipeline"]["history"] if m["role"]=="user"]
words=len(last.split())
played=b["pipeline"]["segmentsBegun"]   # speech segments handed to playback this turn (reset at each turn)
ok = played>=3 and len(users)==1 and bb["bargeIns"]==a["bargeIns"] and bb["selfInterrupts"]==a["selfInterrupts"] and bb["aecActive"] and words>=60 and b["llm"]["lastReason"] in ("eog","stop")
print(("PASS" if ok else "FAIL"), "own reply: spokenSegments=%d userTurns=%d (only the injected one) bargeIns+%d selfInterrupts+%d words=%d reason=%s extraUsers=%r"%(played,len(users),bb["bargeIns"]-a["bargeIns"],bb["selfInterrupts"]-a["selfInterrupts"],words,b["llm"]["lastReason"],users[1:]))
sys.exit(0 if ok else 1)
PY
$D cmd toggle_listening >/dev/null
$D cmd reset_chat >/dev/null

echo "== a real voice injected into a reply at that level still barges in"
scripts/make-utterance.sh "Stop wait tell me about the moon" --gap-ms 300 --rate 150 --out build/utterances/a03-stop.aiff >/dev/null
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source build/utterances/a03-stop.aiff --destination "Documents/a03-stop.aiff" --quiet >/dev/null 2>&1
$D cmd toggle_listening >/dev/null; sleep 1
pstate "$OUT/state-before-barge.json"
$D cmd inject_transcript "{\"text\":\"$LONG\"}" >/dev/null
$D cmd wait_burst '{"timeout":60,"minBurstMs":1300}' 70 > "$OUT/wait_burst.json" 2>&1 || { echo "FAIL wait_burst"; fail=1; }
$D cmd inject_audio '{"path":"a03-stop.aiff"}' 60 > "$OUT/inject_audio.json" 2>&1
$D cmd wait_turn '{"timeout":200}' 210 > "$OUT/wait_turn-barge.json" 2>&1
pstate "$OUT/state-after-barge.json"
python3 - "$OUT/state-before-barge.json" "$OUT/state-after-barge.json" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a)["barge"]; b=json.load(open(sys.argv[2])); b=b.get("result",b)
bb=b["barge"]; users=[m["text"].lower() for m in b["pipeline"]["history"] if m["role"]=="user"]
ok = bb["bargeIns"]-a["bargeIns"]>=1 and bb["selfInterrupts"]==a["selfInterrupts"] and any("tell me about the moon" in u for u in users)
print(("PASS" if ok else "FAIL"), "barge-in: bargeIns+%d latencyMs=%s selfInterrupts+%d"%(bb["bargeIns"]-a["bargeIns"],bb["lastBargeLatencyMs"],bb["selfInterrupts"]-a["selfInterrupts"]))
sys.exit(0 if ok else 1)
PY
$D cmd toggle_listening >/dev/null
[ $fail -eq 0 ] && echo "A03 VALIDATION PASS" || echo "A03 VALIDATION FAIL"
exit $fail
