#!/usr/bin/env bash
# covers: Volocal/Memory/RecallGate.swift Volocal/Memory/RecallBlock.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineRecorder.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift scripts/fixtures/recall-seed.py
# covers: Volocal/Debug/HarnessCommands.swift Volocal/App/SettingsStore.swift Volocal/Settings/MemorySettingsView.swift Volocal/Memory/TimelineStore.swift Volocal/Memory/TimelineTypes.swift Volocal/LLM/LocalLlamaProvider.swift
# serial-audio
# T03 on-device validation (automatic recall): a name, a number and a preference are saved as past conversation
# and put outside the live window; asked in other words, the reply holds each of them, with the chat model on the
# phone and with the Mac server; with recall off it holds none; ten unrelated utterances recall nothing (cosine
# separation recorded in calibration.json); the turn after a recall turn reuses its prompt in full; time to first
# token with recall on against the same turns with recall off; every recall turn's reply carries a mood.
# Evidence -> docs/ai/evidence/T03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T03"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
until_state() {
  local n="$1" expr="$2" end=$(( $(date +%s) + $3 ))
  while :; do
    c "$n" idle_state '{}'
    python3 -I - "$EV/$n.json" "$expr" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
    [ "$(date +%s)" -ge "$end" ] && return 1
    sleep 1
  done
}
# The three questions ask for a saved fact in other words; the three plain ones have nothing to do with anything saved.
ASK=("What number opens the garage?" "What do I call my beagle?" "Is there a food I can't stand?")
PLAIN=("Tell me a joke." "What's the capital of Australia?" "Why is the sky blue?")
MORE=("How do airplanes stay in the air?" "Can you count to ten?" "What should I read next?" "Explain how a rainbow forms." "Sing me a song." "What's two plus two?" "What time zone is Tokyo in?")
seed() {   # forty past turns (three hold the facts), outside the live window, embedded
  c "$1-erase" timeline_erase '{}'
  c "$1-seed" timeline_seed "$(python3 -I scripts/fixtures/recall-seed.py seed)" 60
  c "$1-embedded" embed_backlog '{"wait":true,"timeout":120}' 150
  ck "$EV/$1-embedded.json" 'r["backlog"]==0 and r["vectors"]>=30 and r["embedder"]["loaded"]' "$2: the saved turns have their vectors"
}
# pass <name>: Reset chat, then plain and asking turns in turn; the prefix state after each is kept.
pass() {
  c "$1-reset" reset_chat '{}'
  for i in 0 1 2; do
    c "$1-plain-$i" timeline_turn "{\"text\":\"${PLAIN[$i]}\"}" 90
    c "$1-ask-$i" timeline_turn "{\"text\":\"${ASK[$i]}\"}" 90
  done
  c "$1-rows" timeline_rows '{"last":12}'
}

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-settings get_settings '{}'
MODE=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"]["llm"]["mode"])' "$EV/00-settings.json")
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-llm-before llm_config '{}'
BEFORE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print([r["maxTokens"], r["temperature"], r["userSet"]])' "$EV/00-llm-before.json")
REMOTE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]["llm"]["remote"]; print(json.dumps({"baseURL": r["baseURL"], "modelName": r["modelName"]}))' "$EV/00-settings.json")
# However the run ends, the phone gets its settings back.
restore() {
  c 99-recall set_setting '{"key":"memory.autoRecall","value":true}'
  c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c 99-remote set_remote "$REMOTE"
  c 99-llm llm_config '{"greedy":false}'
  c 99-erase timeline_erase '{}'
}
trap restore EXIT
# Replies are read for a saved fact, so sampling is taken out of them: the same prompt gives the same reply.
c 00-llm llm_config '{"maxTokens":48,"greedy":true}'
c 00-on set_setting '{"key":"memory.autoRecall","value":true}'
c 00-model embed_model '{"action":"download"}' 200
until_state 00-loaded 'r["model"]["state"]=="ready"' 120
ck "$EV/00-loaded.json" 'r["model"]["state"]=="ready"' "the search model is on the phone"

# 1. Gate on the phone: every question about a saved fact gets a block, ten unrelated utterances get none.
seed 01 "local"
c 01-warm recall_probe '{"text":"warm up"}'
c 01-calibration recall_probe "$(python3 -I scripts/fixtures/recall-seed.py probes)" 120
python3 -I scripts/fixtures/recall-seed.py calibration "$EV/01-calibration.json" "$EV/calibration.json" || fail=1

# 2. The chat model on the phone, recall on: each reply holds the saved fact.
pass 02-on
# Seven more unrelated turns: with the three of the pass, ten real turns that recall nothing.
for i in 0 1 2 3 4 5 6; do c "02-more-$i" timeline_turn "{\"text\":\"${MORE[$i]}\"}" 90; done
# 3. The same turns with recall off: no reply holds a fact.
c 03-off set_setting '{"key":"memory.autoRecall","value":false}'
pass 03-off
# The first four of those unrelated turns again: the first-token comparison for a turn that recalls nothing.
for i in 0 1 2 3; do c "03-more-$i" timeline_turn "{\"text\":\"${MORE[$i]}\"}" 90; done
c 03-on set_setting '{"key":"memory.autoRecall","value":true}'
python3 -I scripts/fixtures/recall-seed.py local "$EV" || fail=1

# 4. The Mac server: the block goes out in the request and the reply holds the fact; with recall off it does not.
seed 04 "remote"
c 04-remote set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
c 04-mode set_llm_mode '{"mode":"remoteOnly"}'
c 04-reset reset_chat '{}'
for i in 0 1 2; do c "04-ask-$i" timeline_turn "{\"text\":\"${ASK[$i]}\"}" 90; done
c 04-state state
c 04-rows timeline_rows '{"last":6}'
c 04-off set_setting '{"key":"memory.autoRecall","value":false}'
c 04-off-reset reset_chat '{}'
c 04-off-ask-0 timeline_turn "{\"text\":\"${ASK[0]}\"}" 90
c 04-on set_setting '{"key":"memory.autoRecall","value":true}'
python3 -I scripts/fixtures/recall-seed.py remote "$EV" || fail=1

# The privacy policy says the recalled lines go to a remote server when one answers.
grep -qi "Volocal recalls for the current question are sent to that server" docs/privacy-policy.html && echo "PASS the privacy policy covers recalled lines sent to a remote server" || { echo "FAIL the privacy policy does not mention recalled lines"; fail=1; }

restore; trap - EXIT
ck "$EV/99-llm.json" "[r['maxTokens'], r['temperature'], r['userSet']] == $BEFORE" "the reply cap and sampling are back as they were before the check"
c 99-isolate mic_isolate '{"on":false}'
[ $fail = 0 ] && echo "T03 PASS" || { echo "T03 FAIL"; exit 1; }
