#!/usr/bin/env bash
# X05 on-device validation: turn flow (conversation-feel plan L4). Four injected turns (one untimed warm-up, then three that are checked):
#   - the cached acknowledgements are rendered through the current voice settings (one file per phrase and setting) and play for a measured time;
#   - an acknowledgement is spoken only when the predicted first-token wait is longer than its own playing time (a long seeded wait: spoken; a
#     short one: not, with the reason), is never the same twice in a row, and the reply queues behind it: it played back whole (not cut) and the
#     reply's first audio sounded after it ended;
#   - every turn carries the latency breakdown (final transcript, prefill done, first token, first audio, speech start) in order;
#   - the model reads the settled partial transcript while the words come in: on the turn with it, the first token follows the final transcript
#     sooner than on the turn before it without it (same phone, consecutive turns, equally long words).
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/TurnFlow.swift Volocal/Pipeline/SpokenSegment.swift
# covers: Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/TTS/TTSManager.swift Volocal/Audio/SharedAudioEngine.swift
# covers: Volocal/STT/STTManager.swift Volocal/Debug/HarnessCommandsTurnFlow.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the models on the phone. Evidence -> docs/ai/evidence/X05/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/X05"; mkdir -p "$EV"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
cleanup() { $D cmd turn_flow '{"prefill":true,"reset":true}' >/dev/null 2>&1; $D cmd reset_chat >/dev/null 2>&1; }
trap cleanup EXIT

# Words of a turn: the partial transcripts the recogniser would have shown on the way (every 6th word), and the final one.
words() { python3 -I - "$1" <<'PY'
import json,sys
w=sys.argv[1].split()
print(json.dumps({"partials":[" ".join(w[:n]) for n in range(6,len(w),6)],"final":" ".join(w)}))
PY
}
U0="Why do cats purr when they are happy?"
U1="I have been thinking about learning to play the piano for a long time now, mostly because my grandmother played every evening when I was little, and I would like to understand how a beginner in their thirties with only a few free hours each week should plan the first three months of practice, which exercises matter most, and how to keep going when progress feels slow?"
U2="I have been wondering about taking up gardening on my small balcony for quite a while now, mostly because my uncle grew tomatoes every summer when I was young, and I would like to know how a complete beginner with only a little sunlight and a few free weekends should plan the first season of planting, which vegetables matter most, and how to keep them alive when the weather turns cold?"
U3="I have been dreaming about learning to paint with watercolors for many months now, mostly because my aunt painted by the window every morning when I was a child, and I would like to learn how a beginner in their forties with only a couple of free evenings each week should plan the first three months of lessons, which techniques matter most, and how to continue when results feel disappointing?"

turn() {   # name text seedMs prefill  -> evidence/<name>-*.json
  local name="$1" text="$2" seed="$3" prefill="$4"
  c "$name-flow" turn_flow "{\"prefill\":$prefill,\"seed\":[$seed,$seed,$seed]}"
  words "$text" > "$EV/$name-args.json"
  c "$name-inject" inject_partials "$(cat "$EV/$name-args.json")" 300
  c "$name-wait" wait_turn '{"timeout":150}' 160
}

echo "== deploy"; $D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":300}' 320
$D cmd reset_chat >/dev/null
c 01-render turn_flow '{"prefill":true,"reset":true,"render":true}' 300
ck "$EV/01-render.json" "all(p in r['renderedMs'] and r['renderedMs'][p]>200 for p in r['phrases']) and len(r['cacheFiles'])>=len(r['phrases'])" "every acknowledgement rendered through the current voice settings and cached (one file each)"

echo "== warm-up turn (untimed): the model and the prompt are in steady state before the compared turns"
turn t0 "$U0" 50 false
echo "== turn 1: prefill off, long predicted wait"
turn t1 "$U1" 6000 false
echo "== turn 2: prefill on, short predicted wait"
turn t2 "$U2" 50 true
echo "== turn 3: prefill on, long predicted wait"
turn t3 "$U3" 6000 true
c 20-latency turn_latency '{"last":3}'

python3 -I - "$EV/20-latency.json" > "$EV/summary.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); t=r["turns"]
print(json.dumps({"turns":t,"state":r["state"]},indent=1))
PY

ck "$EV/20-latency.json" "len(r['turns'])==3" "three measured turns"
ck "$EV/20-latency.json" "all(all(t['stagesMs'][k] is not None for k in ('finalTranscript','prefillDone','firstToken','firstAudio','speechStart')) for t in r['turns'])" "latency breakdown present on every turn"
ck "$EV/20-latency.json" "all(0<=t['stagesMs']['finalTranscript']<=t['stagesMs']['prefillDone']<=t['stagesMs']['firstToken']<=t['stagesMs']['firstAudio']<=t['stagesMs']['speechStart'] for t in r['turns'])" "stages in order: final transcript, prefill done, first token, first audio, speech start"
ck "$EV/20-latency.json" "all((t['backchannel'] is None) == (t['backchannelSkip'] is not None) for t in r['turns'])" "every turn either spoke an acknowledgement or says why not"
ck "$EV/20-latency.json" "all(t['predictedWaitMs'] is not None and (t['backchannel'] is None or t['predictedWaitMs']>t['backchannelMs']) for t in r['turns'])" "an acknowledgement is spoken only when the predicted wait is longer than its playing time"
ck "$EV/20-latency.json" "r['turns'][0]['backchannel'] is not None and r['turns'][0]['predictedWaitMs']>r['turns'][0]['backchannelMs']" "turn 1 (long predicted wait): acknowledgement spoken"
ck "$EV/20-latency.json" "r['turns'][1]['backchannel'] is None and r['turns'][1]['backchannelSkip']=='wait-not-longer-than-phrase'" "turn 2 (short predicted wait): no acknowledgement, wait not longer than the phrase"
ck "$EV/20-latency.json" "r['turns'][2]['backchannel'] is not None and r['turns'][2]['backchannel']!=r['turns'][0]['backchannel']" "turn 3: acknowledgement spoken and not the same as the last one spoken"
ck "$EV/20-latency.json" "all(t['backchannel'] is None or (t['backchannelAudibleMs'] is not None and t['backchannelPlayedBackMs'] is not None and t['backchannelPlayedBackMs']>=t['backchannelAudibleMs']+0.9*t['backchannelMs']) for t in r['turns'])" "the acknowledgement played back whole (not cut)"
ck "$EV/20-latency.json" "all(t['backchannel'] is None or t['stagesMs']['speechStart']>=t['backchannelAudibleMs']+0.95*t['backchannelMs'] for t in r['turns'])" "the reply's first audio sounded after the acknowledgement ended (no overlap, no cut)"
ck "$EV/20-latency.json" "r['turns'][0]['partialPrefill'] is False and r['turns'][1]['partialPrefill'] is True and r['state']['partialPrefillRuns']>=2" "the model read the settled partial transcript on the prefill turns only"
ck "$EV/20-latency.json" "r['turns'][1]['firstTokenAfterFinalMs']<r['turns'][0]['firstTokenAfterFinalMs']" "prefill overlap: first token after the final transcript is sooner with the partial read than without (consecutive turns)"
python3 -I - "$EV/20-latency.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for i,t in enumerate(r["turns"],1):
    s=t["stagesMs"]
    print("TURN %d  final=%s prefill=%s first_token=%s first_audio=%s speech_start=%s  firstTokenAfterFinal=%s  partialPrefill=%s  backchannel=%s(%sms) predicted=%s skip=%s"%(i,s["finalTranscript"],s["prefillDone"],s["firstToken"],s["firstAudio"],s["speechStart"],t["firstTokenAfterFinalMs"],t["partialPrefill"],t["backchannel"],t["backchannelMs"],t["predictedWaitMs"],t["backchannelSkip"]))
PY
[ $fail = 0 ] && echo "X05 PASS" || echo "X05 FAIL"
exit $fail
