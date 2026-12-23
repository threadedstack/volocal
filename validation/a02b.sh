#!/usr/bin/env bash
# A02b on-device validation: barge-in gate (R3-17 values), echo-sourced EOU guard (R3-10), post-playback tail,
# real-hardware Mac `say` barge-in, and real phone-speaker echo. Lean: every step is one run proving one criterion.
# covers: Volocal/Audio/BargeGate.swift Volocal/Audio/SharedAudioEngine.swift Volocal/Audio/AudioLevels.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/STT/STTManager.swift Volocal/Debug/HarnessCommands.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the app deployed with models downloaded.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
OUT="${A02B_EVIDENCE:-$ROOT/docs/ai/evidence/A02b}"; mkdir -p "$OUT"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail=0
STORY='Tell me a story about a lighthouse keeper and a storm in exactly ten short sentences, each under 15 words, then stop.'
# One JSON reader for every assertion: `py <file> '<python expr over r>' 'label'`.
py() { python3 - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
pstate() { # devicectl can drop a reply: re-read until the state JSON carries `barge` (a read retry, not a re-run)
  local n; for n in 1 2 3 4 5 6 7 8 9 10; do $D cmd state > "$1" 2>/dev/null; grep -q '"barge"' "$1" && return 0; sleep 3; done; echo "FAIL state read: $1 (no reply after 10 tries)"; fail=1; return 1
}
push() { xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
  --source "$1" --destination "Documents/$2" --quiet >/dev/null 2>&1; }

echo "== deploy"; $D deploy >/dev/null || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":300}' 310 > "$OUT/wait_ready.json" 2>&1 || { echo "FAIL wait_ready"; exit 1; }
MAC_SAY_VOL=${MAC_SAY_VOL:-40}  # 28 was not picked up by the phone microphone at all (no utterance started); 45 was too loud for the room
MAC_VOL0=$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo 38)
trap '[ -f "$(git worktree list --porcelain | awk "/^worktree /{print \$2; exit}")/build/MAC_QUIET" ] || osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null 2>&1; $D cmd set_aec "{\"enabled\":true}" >/dev/null 2>&1; $D cmd set_thermal "{\"state\":\"clear\"}" >/dev/null 2>&1; $D cmd set_sampling "{\"reset\":true}" >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1' EXIT
$D cmd reset_chat >/dev/null
# Other lanes persist per-model sampling and settings on the device: start from the product defaults. The plan
# values (peak-hold 350 ms, margin 0.15, grace 1000 ms, 3 words) are asserted from the live config below.
$D cmd set_sampling '{"reset":true}' >/dev/null
for kv in 'audio.bargeMinWords:3' 'audio.bargeInputFloor:0.15' 'audio.bargeMargin:0.15' 'audio.bargeGraceMs:1000' 'audio.bargeNearEndMs:50'; do
  $D cmd set_setting "{\"key\":\"${kv%%:*}\",\"value\":${kv##*:}}" >/dev/null
done
$D cmd state > "$OUT/state-start.json"
py "$OUT/state-start.json" 'r["barge"]["playerTapInstalled"] and (lambda c: c["minWords"]==3 and abs(c["inputFloor"]-0.15)<1e-4 and abs(c["margin"]-0.15)<1e-4 and c["graceMs"]==1000 and c["outputWindowMs"]==350 and c["inputWindowMs"]==800)(r["barge"]["config"])' \
  "gate config = plan values (peak-hold 350 ms, margin 0.15, grace 1 s, 3 words), player tap installed"
$D cmd toggle_listening >/dev/null; sleep 1

echo "== loopback: the assistant's own words fed back into real ASR at -12 dB (gate by level + echo guard)"
$D cmd self_interrupt_test '{"seconds":45,"echoGain":0.25}' 60 > "$OUT/self_interrupt_test-echo.json" 2>&1
py "$OUT/self_interrupt_test-echo.json" 'r["spoke"] and r["selfInterrupts"]==0 and r["bargeIns"]==0 and r["newUserTurns"]==0 and r["gateRejects"]+r["echoRejects"]>=1' \
  "loopback echo: no self-interrupt, no spurious user turn, gate/echo guard engaged"
$D cmd reset_chat >/dev/null

echo "== inject_audio barge mid-reply: latency < 1 s and the full text reaches the next turn"
push "$(scripts/make-utterance.sh "Stop wait tell me about the moon" --gap-ms 300 --rate 150 --out build/utterances/a02b-stop.aiff)" a02b-stop.aiff
$D cmd toggle_listening >/dev/null; sleep 1
$D cmd inject_transcript "{\"text\":\"$STORY\"}" >/dev/null
$D cmd wait_burst '{"timeout":60,"minBurstMs":1300}' 70 > "$OUT/wait_burst-inject.json" 2>&1 || { echo "FAIL wait_burst"; fail=1; }
$D cmd inject_audio '{"path":"a02b-stop.aiff"}' 60 > "$OUT/inject_audio-stopwait.json" 2>&1
sleep 4; pstate "$OUT/state-after-stopwait.json"
py "$OUT/state-after-stopwait.json" 'r["barge"]["bargeIns"]>=1 and r["barge"]["selfInterrupts"]==0 and r["barge"]["lastBargeLatencyMs"]<1000 and any("stop wait tell me about the" in m["text"].lower() for m in r["pipeline"]["history"] if m["role"]=="user")' \
  "inject_audio barge: latency < 1000 ms, selfInterrupts 0, full text in the next turn"
$D cmd reset_chat >/dev/null

echo "== post-playback tail: a one-word reply right after the assistant ends must be kept by the EchoGuard tail rule"
push "$(scripts/make-utterance.sh "Yes." --gap-ms 300 --out build/utterances/a02b-yes.aiff)" a02b-yes.aiff
$D cmd tail_turn_test '{"path":"a02b-yes.aiff","expect":"yes","gain":0.3,"calibrations":2,"trials":3,"targetMs":300,"requireTailKept":true}' 300 > "$OUT/tail_turn_test.json" 2>&1
py "$OUT/tail_turn_test.json" 'r["trialsPassed"]==3 and r["bargeIns"]==0 and all(t["echoRejects"]==0 and t["inTailWindow"] and t["turnLanded"] and t["tailKept"]>=1 for t in r["trialResults"])' \
  "tail: 3/3 trials start in the 0..600 ms tail, EchoGuard keeps each turn (tailKept>=1), no echo drop, no barge-in"
$D cmd reset_chat >/dev/null

faillog() { $D logpull "a02b-$1" >/dev/null 2>&1; grep -hE "\[barge\]|eou text|restart count" "build/evidence/a02b-$1/"*.log 2>/dev/null | tail -40 > "$OUT/log-$1-failure.txt"; }
# Real hardware: the Mac speaker (`say` at a moderate volume (MAC_SAY_VOL, default 40)) speaks into the phone's real microphone
# while the phone plays a long reply through its own speaker. The Mac volume is restored afterwards.
mac_barge() { # label
  [ -f "$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')/build/MAC_QUIET" ] && { echo "SKIP mac say [$1]: Mac speaker is quiet by user request (build/MAC_QUIET)"; return 0; }
  local label="$1"
  osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null
  $D cmd reset_chat >/dev/null; $D cmd toggle_listening >/dev/null; sleep 1
  $D cmd inject_transcript "{\"text\":\"$STORY\"}" >/dev/null
  $D cmd wait_burst '{"timeout":60,"minBurstMs":1300}' 70 > "$OUT/wait_burst-$label.json" 2>&1 || { echo "FAIL wait_burst ($label)"; fail=1; }
  pstate "$OUT/state-before-macsay-$label.json"
  osascript -e "set volume output volume ${MAC_SAY_VOL}" >/dev/null
  scripts/say-to-phone.sh "Stop wait tell me about the moon" -r 230
  osascript -e "set volume output volume ${MAC_VOL0}" >/dev/null
  sleep 5; pstate "$OUT/state-after-macsay-$label.json"
  python3 - "$OUT/state-before-macsay-$label.json" "$OUT/state-after-macsay-$label.json" "$label" <<'PY' || { fail=1; faillog "$label"; }
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a)["barge"]; b=json.load(open(sys.argv[2])); b=b.get("result",b)
bb=b["barge"]; label=sys.argv[3]
users=[m["text"].lower() for m in b["pipeline"]["history"] if m["role"]=="user"]
ok = bb["bargeIns"]-a["bargeIns"]>=1 and bb["selfInterrupts"]==a["selfInterrupts"] and bb["lastBargeLatencyMs"]<1000 and any("tell me about the moon" in u for u in users)
print(("PASS" if ok else "FAIL"), "mac say [%s]: real barge-in latencyMs=%s selfInterrupts+%d userTurns=%d"%(label,bb["lastBargeLatencyMs"],bb["selfInterrupts"]-a["selfInterrupts"],len(users)))
sys.exit(0 if ok else 1)
PY
  $D cmd reset_chat >/dev/null
}
echo "== real hardware: Mac say barge-in (< 1 s), then again after simulate_route_change"
mac_barge macsay
$D cmd toggle_listening >/dev/null; sleep 1
$D cmd simulate_route_change > "$OUT/simulate_route_change.json" 2>&1
py "$OUT/simulate_route_change.json" 'r["restarts"]==1 and r["tapRateRecovered"] and r["aecActive"] and r["engineRunning"]' "route change: one restart, tap rate recovered, AEC on"
sleep 2
mac_barge macsay-after-route

story_turn() { # label: the phone speaks a bounded story through its own speaker into its own live mic, no injection, no user
  $D cmd reset_chat >/dev/null; pstate "$OUT/state-before-$1.json"
  $D cmd toggle_listening >/dev/null; sleep 1
  # Repeat penalty 1.15: greedy decoding with the longer mood instruction loops on one sentence and never stops.
  # Greedy + fixed seed + a bounded prompt: the reply is ~250 tokens against a cap of 800, so it ends on the model's
  # own stop (state llm.lastReason eog/stop, never "max"), never on the token cap (what cut earlier replies mid-sentence).
  $D cmd set_sampling '{"temperature":0,"seed":7,"maxTokens":800,"penaltyRepeat":1.15}' >/dev/null
  # The thermal governor caps a reply at 96 tokens once the phone is hot (the earlier steps of this run heat it), which
  # ends the story on the cap instead of its own stop. Pin it to nominal for the bounded story; restored on exit.
  $D cmd set_thermal '{"state":"nominal"}' >/dev/null
  $D cmd inject_transcript "{\"text\":\"$STORY\"}" >/dev/null
  sleep 2; $D cmd wait_turn '{"timeout":150}' 160 > "$OUT/wait_turn-$1.json" 2>&1
  sleep 4; pstate "$OUT/state-after-$1.json"
  $D cmd set_thermal '{"state":"clear"}' >/dev/null
}
echo "== real acoustic, AEC on: phone speaker into its own mic, reply complete, no barge-in, no spurious turn"
story_turn acoustic
python3 - "$OUT/state-before-acoustic.json" "$OUT/state-after-acoustic.json" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a)["barge"]; b=json.load(open(sys.argv[2])); b=b.get("result",b)
bb=b["barge"]; last=b["pipeline"]["lastAssistant"]; users=[m for m in b["pipeline"]["history"] if m["role"]=="user"]
words=len(last.split())
ok = bb["bargeIns"]==a["bargeIns"] and bb["aecActive"] and len(users)==1 and words>=60 and last.rstrip()[-1] in ".!?\"'" and b["llm"]["lastReason"] in ("eog","stop")
print(("PASS" if ok else "FAIL"), "acoustic AEC on: bargeIns+0 userTurns=%d words=%d reason=%s end=%r gateRejects+%d echoRejects+%d"%(len(users),words,b["llm"]["lastReason"],last[-30:],bb["gateRejects"]-a["gateRejects"],bb["echoRejects"]-a["echoRejects"]))
sys.exit(0 if ok else 1)
PY

echo "== real phone-speaker echo, AEC off: the uncancelled echo reaches the gate and the echo guard"
$D cmd reset_chat >/dev/null
$D cmd set_aec '{"enabled":false}' > "$OUT/set_aec-off.json" 2>&1
story_turn echo
$D cmd set_aec '{"enabled":true}' >/dev/null
python3 - "$OUT/state-before-echo.json" "$OUT/state-after-echo.json" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a)["barge"]; b=json.load(open(sys.argv[2])); b=b.get("result",b)
bb=b["barge"]; users=[m for m in b["pipeline"]["history"] if m["role"]=="user"]
g=bb["gateRejects"]-a["gateRejects"]; e=bb["echoRejects"]-a["echoRejects"]
ok = (g>0 or e>0) and not bb["aecActive"] and bb["bargeIns"]==a["bargeIns"] and bb["selfInterrupts"]==a["selfInterrupts"] and len(users)==1 and b["llm"]["lastReason"] in ("eog","stop")
print(("PASS" if ok else "FAIL"), "real echo (AEC off): gateRejects+%d echoRejects+%d bargeIns+0 selfInterrupts+0 userTurns=%d"%(g,e,len(users)))
sys.exit(0 if ok else 1)
PY

$D logpull a02b-full >/dev/null 2>&1; grep -hE "\[barge\]|\[audio\] restart" "build/evidence/a02b-full/$(ls -t build/evidence/a02b-full | head -1)" > "$OUT/a02b-log-excerpt.txt"
[ $fail -eq 0 ] && echo "A02B VALIDATION PASS" || echo "A02B VALIDATION FAIL"
exit $fail
