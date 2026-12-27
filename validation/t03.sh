#!/usr/bin/env bash
# covers: Volocal/Memory/RecallGate.swift Volocal/Memory/RecallBlock.swift Volocal/Memory/RecallBudget.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineRecorder.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/IdleWork.swift Volocal/Models/ConversationModel.swift Volocal/LLM/LLMBackend.swift
# covers: Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/RecallBudgetReader.swift Volocal/Memory/TimelineHub.swift Volocal/LLM/LlamaContext.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsSearch.swift Volocal/Debug/HarnessCommandsTimeline.swift
# covers: Volocal/App/SettingsStore.swift Volocal/Settings/MemorySettingsView.swift Volocal/Memory/TimelineStore.swift Volocal/Memory/TimelineTypes.swift scripts/fixtures/recall-seed.py docs/ai/evidence/T03/calibration.json
# serial-audio
# T03 on-device validation (automatic recall, the phone's own model): a name, a number and a preference are saved as past
# conversation and are outside the live window (Reset chat; no notes exist yet); asked in other words the reply holds each of
# them; a name asked alone is recalled by the term-kind rule; with recall off none of it is; the committed calibration set's decisions on the
# phone (no unrelated query accepted, positives found as recorded) and the phone-against-Mac vector drift are recorded; the turn after a recall
# turn does not read the block again; the block follows the wait the user sets; every recall turn's reply carries a mood.
# First-token times with recall on and off are reported (4.6 rows). The search model is downloaded only when it is not on the phone.
# The phone's per-query recall time (phone-probes.json) and the hub-sum write, delete, scan and rebuild cost (hub-cost-phone.json) are recorded.
# Evidence -> docs/ai/evidence/T03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T03"; mkdir -p "$EV" "$ROOT/build/evidence"
# Only this check's own files are replaced; the calibration, its vectors and the rules results are committed evidence.
find "$EV" -maxdepth 1 \( -name '0[0-5]-*.json' -o -name '99-*.json' -o -name 'phone-probes.json' -o -name 'phone-drift.json' -o -name 'hub-cost-phone.json' -o -name 'local-summary.json' \) -delete
D=scripts/device.sh
F=scripts/fixtures/recall-seed.py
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
# pass <name>: Reset chat, then plain and asking turns in turn; the prefix state after each is kept.
pass() {
  c "$1-reset" reset_chat '{}'
  for i in 0 1 2; do
    c "$1-plain-$i" timeline_turn "{\"text\":\"${PLAIN[$i]}\"}" 90
    c "$1-ask-$i" timeline_turn "{\"text\":\"${ASK[$i]}\"}" 90
  done
  c "$1-rows" timeline_rows '{"last":12}'
}

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-settings get_settings '{}'
MODE=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["result"]["llm"]["mode"])' "$EV/00-settings.json")
# The wait the phone had before this check (a number, or "auto"): put back after the check.
WAIT0=$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))["result"].get("memory",{}).get("longestWaitSeconds"); print(json.dumps(v if v else "auto"))' "$EV/00-settings.json")
RECALL0=$(python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["result"]["memory"]["autoRecall"]))' "$EV/00-settings.json")   # put back after the check
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-llm-before llm_config '{}'
BEFORE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print([r["maxTokens"], r["temperature"], r["userSet"]])' "$EV/00-llm-before.json")
REMOTE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]["llm"]["remote"]; print(json.dumps({"baseURL": r["baseURL"], "modelName": r["modelName"]}))' "$EV/00-settings.json")
# However the run ends, the phone gets its settings back.
restore() {
  c 99-hold idle_hold '{"jobs":[]}'
  c 99-isolate mic_isolate '{"on":false}'
  c 99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  c 99-wait set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}"
  c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c 99-remote set_remote "$REMOTE"
  c 99-llm llm_config '{"greedy":false}'
  c 99-erase timeline_erase '{}'
}
trap restore EXIT
# Replies are read for a saved fact, so sampling is taken out of them: the same prompt gives the same reply.
c 00-llm llm_config '{"maxTokens":48,"greedy":true}'
c 00-on set_setting '{"key":"memory.autoRecall","value":true}'
c 00-model embed_model '{"action":"state"}'
if ! python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["result"]["model"]["state"]=="ready" else 1)' "$EV/00-model.json"; then
  c 00-download embed_model '{"action":"download"}' 200   # returns when the download has finished
fi
c 00-loaded embed_model '{"action":"load"}' 60
ck "$EV/00-loaded.json" 'r["model"]["state"]=="ready"' "the search model is on the phone"

# 1. The saved turns, embedded, and the phone's scores against the calibration made with the same search model.
c 00-hold idle_hold '{"jobs":["notes"]}'   # the saved turns stay the only memory for the whole run
c 01-erase timeline_erase '{}'
c 01-seed timeline_seed "$(python3 -I $F seed)" 60
c 01-embedded embed_backlog '{"wait":true,"timeout":120}' 150
ck "$EV/01-embedded.json" 'r["backlog"]==0 and r["vectors"]>=90 and r["embedder"]["loaded"]' "the saved turns have their vectors"
# Reset chat keeps notes, and no notes exist before the note job (C04): the facts are outside the window and nowhere else.
c 01-state timeline_state '{}'
ck "$EV/01-state.json" 'r["notes"]==0 and r["summaries"]==0 and r["facts"]==0' "no notes, summaries or facts exist: the saved turns are the only memory"
c 01-warm recall_probe '{"text":"warm up"}'
# The phone's embeddings of the calibration rows and queries, against the Mac's that the cut was fitted on (the drift is recorded). To fit the cut
# on the phone's vectors instead: RECALL_PHONE_DUMP=<this file's result> python3 scripts/fixtures/recall-rules3.py <gguf> <results> and commit
# docs/ai/evidence/T03/calibration.json.
c 01-dump embed_dump "$(python3 $F dumpargs)" 120
python3 -I $F drift "$EV/01-dump.json" "$EV/phone-drift.json" || fail=1
c 01-probes recall_probe "$(python3 -I $F probes)" 150
python3 -I $F phone "$EV/01-probes.json" "$EV/phone-probes.json" || fail=1
# The cost of the running hub sum on the phone: per write, per delete, per recall scan with the decision, per rebuild.
c 01-cost-4000 hub_cost '{"rows":4000}' 120
c 01-cost-40000 hub_cost '{"rows":40000}' 240
python3 -I $F hubcost "$EV" "$EV/hub-cost-phone.json" || fail=1

# The wait the user accepts, on the calibration rows alone (before any live turn adds rows that restate the same facts, which would make the one-exchange
# and the two-exchange blocks the same, and after one measured turn): one exchange alone and both together are probed with a long wait; a wait between their measured sizes then admits
# one, and the block stays within the read speed times the wait.
# The read speed is the model's measured one, so one turn that recalls nothing is read first (it adds two rows that restate no fact).
c 05-warm timeline_turn '{"text":"Please say hello."}' 90
c 05-wait-long set_setting '{"key":"memory.longestWaitSeconds","value":60}'
c 05-one recall_probe "{\"text\":\"${ASK[1]}\"}"
c 05-big recall_probe "{\"text\":\"$BOTH\"}"
W=$(python3 -I $F smallwait "$EV/05-one.json" "$EV/05-big.json") || { echo "FAIL 05: no wait lies between one exchange and both"; fail=1; W=""; }
if [ -n "$W" ]; then
c 05-wait-short set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$W}"
c 05-small recall_probe "{\"text\":\"$BOTH\"}"
python3 -I $F timebound "$EV" 05 || fail=1
fi
c 05-wait-back set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}"
# Steps 2 and 3 test the rules that pick hits, not the time bound (step 05): a long wait leaves the free cells as the only bound.
c 02-wait set_setting '{"key":"memory.longestWaitSeconds","value":60}'

# 2. The chat model on the phone, recall on: each reply holds the saved fact; the word asked alone is found by the text branch.
pass 02-on
c 02-exact-on timeline_turn '{"text":"Zbigniew"}' 90
# 3. The same turns with recall off: no reply holds a fact, no block.
c 03-off set_setting '{"key":"memory.autoRecall","value":false}'
pass 03-off
c 03-exact-off timeline_turn '{"text":"Zbigniew"}' 90
c 03-on set_setting '{"key":"memory.autoRecall","value":true}'
c 03-wait-back set_setting "{\"key\":\"memory.longestWaitSeconds\",\"value\":$WAIT0}"
python3 -I $F local "$EV" || fail=1

# The privacy policy says the recalled lines go to a remote server when one answers.
grep -qi "that Volocal recalls for the current question" docs/privacy-policy.html && grep -qi "are sent to that server so it can answer" docs/privacy-policy.html && echo "PASS the privacy policy covers recalled lines sent to a remote server" || { echo "FAIL the privacy policy does not mention recalled lines"; fail=1; }

restore; trap - EXIT
ck "$EV/99-llm.json" "[r['maxTokens'], r['temperature'], r['userSet']] == $BEFORE" "the reply cap and sampling are back as they were before the check"
[ $fail = 0 ] && echo "T03 PASS" || { echo "T03 FAIL"; exit 1; }
