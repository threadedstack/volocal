#!/usr/bin/env bash
# X03 on-device validation: real-mic end-to-end (Mac `say` -> phone mic -> STT -> LLM -> TTS) and barge-in
# (phase sequence speaking->interrupted->listening, latency < 1 s, no self-interrupt over a 60 s reply).
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommands.swift Volocal/STT/STTManager.swift
# covers: Volocal/Audio/BargeGate.swift scripts/say-to-phone.sh scripts/make-utterance.sh
# serial-audio
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${X03_EVIDENCE:-$ROOT/docs/ai/evidence/X03}"; mkdir -p "$OUT"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail=0
STORY='Tell me a story about a lighthouse keeper and a storm in exactly ten short sentences, each under 15 words, then stop.'
py() { python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
pstate() { local n; for n in 1 2 3 4 5; do $D cmd state > "$1" 2>/dev/null; grep -q '"phaseTrace"' "$1" && return 0; sleep 2; done; return 1; }
push() { xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source "$1" --destination "Documents/$2" --quiet >/dev/null 2>&1; }
MAIN="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
QUIET=0; [ -f "$MAIN/build/MAC_QUIET" ] && QUIET=1
MAC_SAY_VOL=${MAC_SAY_VOL:-28}
MAC_VOL0=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo 38)

echo "== deploy"; $D deploy >/dev/null || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":300}' 310 > "$OUT/wait_ready.json" 2>&1 || { echo "FAIL wait_ready"; exit 1; }
trap '[ $QUIET = 1 ] || osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null 2>&1; $D cmd set_aec "{\"enabled\":true}" >/dev/null 2>&1; $D cmd set_sampling "{\"reset\":true}" >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1' EXIT
$D cmd reset_chat >/dev/null; $D cmd set_sampling '{"reset":true}' >/dev/null
for kv in 'audio.bargeMinWords:3' 'audio.bargeInputFloor:0.15' 'audio.bargeMargin:0.15' 'audio.bargeGraceMs:1000'; do
  $D cmd set_setting "{\"key\":\"${kv%%:*}\",\"value\":${kv##*:}}" >/dev/null
done

# Asserts the ordered phase trace holds `speaking -> end:interrupted:<cause> -> listening` and the barge latency < 1 s.
check_seq() { # state-json label cause
python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); p=r["pipeline"]["phaseTrace"]; L=[e["label"] for e in p]
cause=sys.argv[3]; ok=False
for i,l in enumerate(L):
    if l=="end:interrupted:"+cause and i>0 and L[i-1]=="speaking" and "listening" in L[i+1:i+3]: ok=True
b=r["barge"]; lat=b["lastBargeLatencyMs"]
if cause=="bargeIn": ok = ok and lat is not None and lat<1000
ok = ok and b["selfInterrupts"]==0
print(("PASS " if ok else "FAIL ")+"%s: phases speaking->end:interrupted:%s->listening, latencyMs=%s selfInterrupts=%s"%(sys.argv[2],cause,lat,b["selfInterrupts"]))
sys.exit(0 if ok else 1)
PY
}

echo "== real-mic E2E: Mac say -> phone mic -> STT (>=80% words) -> reply"
if [ $QUIET = 1 ]; then echo "SKIP mac say: Mac speaker quiet by user request (build/MAC_QUIET)"
else
  SENT="Tell me a story about a robot"
  $D cmd reset_chat >/dev/null; $D cmd toggle_listening >/dev/null; sleep 1
  osascript -e "set volume output volume ${MAC_SAY_VOL}" >/dev/null
  scripts/say-to-phone.sh "$SENT" -r 180
  osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null
  sleep 2; $D cmd wait_turn '{"timeout":120}' 130 > "$OUT/wait_turn-e2e.json" 2>&1; sleep 3
  pstate "$OUT/state-e2e.json"
  python3 - "$OUT/state-e2e.json" "$SENT" <<'PY' || fail=1
import json,sys,re
r=json.load(open(sys.argv[1])); r=r.get("result",r)
users=[m["text"] for m in r["pipeline"]["history"] if m["role"]=="user"]
want=re.findall(r"[a-z']+",sys.argv[2].lower()); got=set(re.findall(r"[a-z']+",(users[0] if users else "").lower()))
m=sum(w in got for w in want)/len(want)
ok=bool(users) and m>=0.8 and bool(r["pipeline"]["lastAssistant"].strip())
print(("PASS " if ok else "FAIL ")+"E2E: heard=%r wordMatch=%.2f reply=%d chars"%(users[:1],m,len(r["pipeline"]["lastAssistant"])))
sys.exit(0 if ok else 1)
PY
fi

echo "== barge-in x3 via inject_audio 'stop wait' mid-reply"
push "$(scripts/make-utterance.sh "Stop wait tell me about the moon" --gap-ms 300 --out build/utterances/x03-stop.aiff)" x03-stop.aiff
for n in 1 2 3; do
  $D cmd reset_chat >/dev/null; $D cmd toggle_listening >/dev/null; sleep 1
  $D cmd inject_transcript "{\"text\":\"$STORY\"}" >/dev/null
  $D cmd wait_burst '{"timeout":60,"minBurstMs":1300}' 70 > "$OUT/wait_burst-$n.json" 2>&1 || { echo "FAIL wait_burst $n"; fail=1; }
  $D cmd inject_audio '{"path":"x03-stop.aiff"}' 60 > "$OUT/inject_audio-$n.json" 2>&1
  sleep 3; pstate "$OUT/state-barge-$n.json"
  check_seq "$OUT/state-barge-$n.json" "inject_audio barge $n" bargeIn
done

echo "== acoustic barge-in: Mac say 'stop, wait' over the phone's own reply"
if [ $QUIET = 1 ]; then echo "SKIP mac say barge: Mac speaker quiet by user request (build/MAC_QUIET)"
else
  $D cmd reset_chat >/dev/null; $D cmd toggle_listening >/dev/null; sleep 1
  $D cmd inject_transcript "{\"text\":\"$STORY\"}" >/dev/null
  $D cmd wait_burst '{"timeout":60,"minBurstMs":1300}' 70 > "$OUT/wait_burst-mac.json" 2>&1 || { echo "FAIL wait_burst mac"; fail=1; }
  osascript -e "set volume output volume ${MAC_SAY_VOL}" >/dev/null
  scripts/say-to-phone.sh "Stop wait tell me about the moon" -r 230
  osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null
  sleep 5; pstate "$OUT/state-barge-mac.json"
  check_seq "$OUT/state-barge-mac.json" "acoustic barge" bargeIn
fi

echo "== 60 s of the phone's own speech into its own mic: no self-interrupt (AEC), no spurious user turn"
$D cmd reset_chat >/dev/null; $D cmd toggle_listening >/dev/null; sleep 1
$D cmd self_interrupt_test '{"seconds":60}' 80 > "$OUT/self_interrupt_test.json" 2>&1
py "$OUT/self_interrupt_test.json" 'r["selfInterrupts"]==0 and r["bargeIns"]==0 and r["newUserTurns"]==0' "60 s silent-mic run: selfInterrupts 0, no spurious turn"

[ $fail -eq 0 ] && echo "X03 VALIDATION PASS" || echo "X03 VALIDATION FAIL"
exit $fail
