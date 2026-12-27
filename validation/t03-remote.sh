#!/usr/bin/env bash
# covers: Volocal/Memory/RecallGate.swift Volocal/Memory/RecallBlock.swift Volocal/Memory/RecallBudget.swift Volocal/Memory/TimelineSearch.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/RecallBudgetReader.swift Volocal/Memory/TimelineHub.swift
# covers: Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift Volocal/App/SettingsStore.swift scripts/fixtures/recall-seed.py docs/privacy-policy.html
# serial-audio
# T03 on-device validation (automatic recall, the remote path): the saved facts are outside the live window; with the Mac server
# answering, the request it receives carries the recall block, exactly as RecallBlock rendered it for those hits, in front of the question, and each
# reply holds the fact; with recall off the request carries
# none and the reply does not; before a remote turn is measured only the free cells bound the block and after it the endpoint's
# read speed is measured; every reply carries a mood; the privacy policy says recalled lines go to a configured remote server.
# The name asked alone, the unrelated turns and the wait follow the local check. The search model is downloaded only when it is not on the phone.
# The remote request has no `[mood:` prefill (the spec leaves it to the local backend); the block's "Answer the question below from these facts" line is what
# makes the served model use it (docs/ai/evidence/T03/remote-phrasing.json, wording-results.json).
# Evidence -> docs/ai/evidence/T03/ (files named 04-*).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T03"; mkdir -p "$EV" "$ROOT/build/evidence"
rm -f "$EV"/04-*.json "$EV"/r00-*.json "$EV"/r99-*.json
D=scripts/device.sh
F=scripts/fixtures/recall-seed.py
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
ASK=(); while IFS= read -r q; do ASK+=("$q"); done < <(python3 -I $F ask)   # one list for both paths: scripts/fixtures/recall-seed.py
PLAIN=("Tell me a joke." "What's the capital of Australia?" "What is the speed of light?")
BOTH="What do I call my beagle and when is Dana getting married?"

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/r00-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c r00-ready wait_ready '{"timeout":240}' 260
c r00-isolate mic_isolate '{"on":true}'
c r00-settings get_settings '{}'
MODE=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"]["llm"]["mode"])' "$EV/r00-settings.json")
c r00-llm-before llm_config '{}'
RECALL0=$(python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["result"]["memory"]["autoRecall"]))' "$EV/r00-settings.json")   # put back after the check
BEFORE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print([r["maxTokens"], r["temperature"], r["userSet"]])' "$EV/r00-llm-before.json")
REMOTE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]["llm"]["remote"]; print(json.dumps({"baseURL": r["baseURL"], "modelName": r["modelName"]}))' "$EV/r00-settings.json")
restore() {
  c r99-hold idle_hold '{"jobs":[]}'
  c r99-isolate mic_isolate '{"on":false}'
  c r99-wait set_setting '{"key":"memory.longestWaitSeconds","value":"auto"}'
  c r99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  c r99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c r99-remote set_remote "$REMOTE"
  c r99-llm llm_config '{"greedy":false}'
  c r99-erase timeline_erase '{}'
}
trap restore EXIT
# Replies are read for a saved fact, so sampling is taken out of them: the same prompt gives the same reply.
c r00-llm llm_config '{"maxTokens":48,"greedy":true}'
c r00-on set_setting '{"key":"memory.autoRecall","value":true}'
c r00-model embed_model '{"action":"state"}'
if ! python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["result"]["model"]["state"]=="ready" else 1)' "$EV/r00-model.json"; then
  c r00-download embed_model '{"action":"download"}' 200
fi
c r00-loaded embed_model '{"action":"load"}' 60
ck "$EV/r00-loaded.json" 'r["model"]["state"]=="ready"' "the search model is on the phone"
c 00-hold idle_hold '{"jobs":["notes"]}'   # the saved turns stay the only memory for the whole run
c 04-erase timeline_erase '{}'
c 04-seed timeline_seed "$(python3 -I $F seed)" 60
c 04-embedded embed_backlog '{"wait":true,"timeout":120}' 150
ck "$EV/04-embedded.json" 'r["backlog"]==0 and r["vectors"]>=90 and r["embedder"]["loaded"]' "the saved turns have their vectors"
c 04-notes timeline_state '{}'
ck "$EV/04-notes.json" 'r["notes"]==0 and r["summaries"]==0 and r["facts"]==0' "no notes, summaries or facts exist: the saved turns are the only memory"

# The Mac server answers, sampling taken out of the replies.
c 04-remote set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
c 04-mode set_llm_mode '{"mode":"remoteOnly"}'
c 04-reset reset_chat '{}'
for i in 0 1 2; do c "04-ask-$i" timeline_turn "{\"text\":\"${ASK[$i]}\"}" 90; c "04-body-$i" last_remote_body '{}'; done
c 04-body last_remote_body '{}'
c 04-state state
c 04-rows timeline_rows '{"last":6}'
c 04-off set_setting '{"key":"memory.autoRecall","value":false}'
c 04-off-reset reset_chat '{}'
c 04-off-ask-0 timeline_turn "{\"text\":\"${ASK[0]}\"}" 90
c 04-off-body last_remote_body '{}'
c 04-on set_setting '{"key":"memory.autoRecall","value":true}'
# The word asked alone, recall on and off; unrelated turns.
c 04-exact-reset reset_chat '{}'
c 04-exact-on timeline_turn '{"text":"Zbigniew"}' 90
c 04-exact-off-set set_setting '{"key":"memory.autoRecall","value":false}'
c 04-exact-off timeline_turn '{"text":"Zbigniew"}' 90
c 04-exact-on-set set_setting '{"key":"memory.autoRecall","value":true}'
for i in 0 1 2; do c "04-plain-$i" timeline_turn "{\"text\":\"${PLAIN[$i]}\"}" 90; done
# The wait: one exchange alone and both together with a long wait, then a wait between their sizes.
c 04-t-wait-long set_setting '{"key":"memory.longestWaitSeconds","value":60}'
c 04-t-one recall_probe "{\"text\":\"${ASK[1]}\"}"
c 04-t-big recall_probe "{\"text\":\"$BOTH\"}"
W=$(python3 -I $F smallwait "$EV/04-t-one.json" "$EV/04-t-big.json") || { echo "FAIL no wait between the sizes of one exchange and both"; exit 1; }
c 04-t-wait-short set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$W}"
c 04-t-small recall_probe "{\"text\":\"$BOTH\"}"
python3 -I $F remote "$EV" || fail=1

grep -qi "that Volocal recalls for the current question" docs/privacy-policy.html && grep -qi "are sent to that server so it can answer" docs/privacy-policy.html && echo "PASS the privacy policy covers recalled lines sent to a remote server" || { echo "FAIL the privacy policy does not mention recalled lines"; fail=1; }

restore; trap - EXIT
ck "$EV/r99-llm.json" "[r['maxTokens'], r['temperature'], r['userSet']] == $BEFORE" "the reply cap and sampling are back as they were before the check"
[ $fail = 0 ] && echo "T03 REMOTE PASS" || { echo "T03 REMOTE FAIL"; exit 1; }
