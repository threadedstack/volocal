#!/usr/bin/env bash
# covers: Volocal/LLM/RecallBudgetReader.swift scripts/fixtures/recall-seed.py Volocal/Persona Volocal/Memory/TimelineTopics.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineStore.swift Volocal/Memory/TimelineRecorder.swift Volocal/Memory/RecallBlock.swift Volocal/Memory/TimelineTypes.swift Volocal/Models/ConversationModel.swift Volocal/LLM/LLMBackend.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/IdleWork.swift Volocal/Settings/RuleListView.swift Volocal/Settings/RuleEditorView.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Debug/HarnessCommandsSearch.swift
# serial-audio
# R01b on-device check (context plan 4.13, estimated 5 minutes): a topic rule is injected beside a message about its topic only, once per
# window, is followed on that turn, is absent off-topic, after the window moved on and when switched off, is injected again after
# Erase memory (the index is rebuilt); the mood tag is on every reply. Evidence -> docs/ai/evidence/R01/.
# Worst case (per-step caps, plus deploy and the ready wait): 6 real turns at 60 s = 360, 2 backlog waits at 30 = 60, fill_window 20 (in practice under 5),
# step 8: seed 30 + backlog wait 30 + 15 probes at 4 = 120; step 9 (tab, no model turn): 4 UI commands at 5 = 20; total 580 s. Typical run about 150 s.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/R01"; mkdir -p "$EV"
fail=0
t0=$SECONDS   # the start of the run: `say` shadows it with its own for the steps it times
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
  echo "step $1: $((SECONDS-t0)) s on the phone"
}
c() { local n="$1"; shift; scripts/device.sh cmd "$@" > "$EV/$n.json" 2>&1; }
# A name the search model splits into several word pieces: the term-kind rule decides, which a single topic phrase needs (the gap statistic needs two rows).
TOPIC="Zbigniew the beagle"
RULE="End every reply with the single word KUMQUAT."
ON="Tell me about Zbigniew in one short sentence."
ON2="What does Zbigniew like to eat?"
OFF="Say hello in one short sentence."

scripts/device.sh deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# What this run changes is read first and put back on every exit path.
c 00-orig state '{}'
c 00-orig-rules rules_state '{}'
c 00-orig-settings get_settings '{}'
read -r ORIGMODE ORIGURL ORIGMODEL < <(python3 -I - "$EV/00-orig.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["settings"]["llm"]
print(r["mode"], r["remote"]["baseURL"], r["remote"]["modelName"])
PY
)
ORIGRECALL=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); r=r.get("result",r); print(json.dumps(r["memory"]["autoRecall"]))' "$EV/00-orig-settings.json")
[ -n "$ORIGMODE" ] && [ -n "$ORIGRECALL" ] || { echo FAIL "could not read the settings this check changes"; exit 1; }
ORIGMIC=false   # the app was just deployed: it starts with the microphone not isolated
restore() {
  scripts/device.sh cmd idle_hold '{"jobs":[]}' > "$EV/exit-hold.json" 2>&1
  scripts/device.sh cmd rules_state '{"op":"clear"}' > "$EV/exit-clear.json" 2>&1
  python3 -I - "$EV/00-orig-rules.json" <<'PY' | while IFS= read -r line; do scripts/device.sh cmd rules_state "$line" >> "$EV/exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"],"topic":x.get("topic")}))
PY
  scripts/device.sh cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$ORIGRECALL}" > "$EV/exit-recall.json" 2>&1
  scripts/device.sh cmd set_llm_mode "{\"mode\":\"$ORIGMODE\"}" > "$EV/exit-mode.json" 2>&1
  scripts/device.sh cmd set_remote "{\"baseURL\":\"$ORIGURL\",\"modelName\":\"$ORIGMODEL\"}" > "$EV/exit-remote.json" 2>&1
  scripts/device.sh cmd mic_isolate "{\"on\":$ORIGMIC}" > "$EV/exit-mic.json" 2>&1
  return 0
}
trap restore EXIT
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
# The rule rides with the gate, not with the Memory tab's recall switch: recall is off for this check.
c 00-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
c 00-hold idle_hold '{"jobs":["notes"]}'   # the notes job would run ahead of the embedding of the seeded turns and the phrases: no note is written during the run
c 00-loaded embed_model '{"action":"state"}'   # a required model: on the phone with the others and loaded before the conversation opens
ck "$EV/00-loaded.json" 'r["model"]["state"]=="ready" and r["embedder"]["loaded"]' "the search model is on the phone and loaded"
c 00-reset reset_chat '{}'
c 00-clear rules_state '{"op":"clear"}'

# 1. A topic rule: stored with its phrase, indexed as a row of its own kind (text row at once, vector in an idle break), not an always-rule.
c 01-add rules_state "$(python3 -I -c 'import json,sys; print(json.dumps({"op":"add","text":sys.argv[1],"topic":sys.argv[2]}))' "$RULE" "$TOPIC")"
c 01-wait embed_backlog '{"wait":true,"timeout":30}' 40   # the idle breaks write the phrase's vector
c 01-index rules_state '{}'
ck "$EV/01-index.json" 'r["count"]==1 and r["always"]==[] and r["topicRules"][0]["topic"]=="'"$TOPIC"'" and r["rules"][0]["topic"]=="'"$TOPIC"'"' "the rule is stored with its topic and is not an always-rule"
ck "$EV/01-index.json" 'r["rules"][0]["id"] in r["topicIndex"]["texts"] and r["rules"][0]["id"] in r["topicIndex"]["vectors"]' "the phrase is indexed: a text row and a vector"
ck "$EV/01-index.json" 'r["budget"]["rul"]==0' "a topic rule is not in the system prompt: rul is 0"
HEAD=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("result",d)["topicHeader"])' "$EV/01-index.json")
[ -n "$HEAD" ] || { echo "FAIL could not read the rules header"; exit 1; }
say() { local t0=$SECONDS; c "$1" timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$2")" 60; c "$1-state" state '{}'; c "$1-req" last_prompt '{}'
  python3 -I - "$EV/$1-req.json" "$HEAD" > "$EV/$1-count.json" <<'PY'

import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
prompt=r(sys.argv[1])["lastPrompt"]; head=sys.argv[2]
print(json.dumps({"n":prompt.count(head),"rule":"KUMQUAT" in prompt}))
PY
}
mood() { ck "$EV/$1-state.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "$2: the reply starts with a mood tag"; }

# 2. Off the topic, first: no rule block in the request and the reply does not follow the rule.
say 02 "$OFF"
ck "$EV/02-count.json" 'r["n"]==0 and not r["rule"]' "off the topic: no rule block in the request"
ck "$EV/02.json" 'r["reply"].upper().find("KUMQUAT")<0' "off the topic: the reply does not follow the rule"
mood 02 "off the topic"
# 3. On the topic: the rule block is in the request once, the reply follows it, the transcript shows only the user's words.
say 03 "$ON"
ck "$EV/03-count.json" 'r["n"]==1 and r["rule"]' "on the topic: the rule block is in the request, once"
ck "$EV/03.json" 'r["reply"].upper().find("KUMQUAT")>=0' "on the topic: the reply follows the rule"
mood 03 "on the topic"
# 4. Once per window: its text is still in a message the window keeps, so the next turn on the topic does not carry it again.
say 04 "$ON2"
ck "$EV/04-count.json" 'r["n"]==1' "once per window: still one block in the request"
# 5. A rule whose carrying message has left the prompt window is injected again. The carrier is put out of the window without model turns
# (`fill_window` appends plain exchanges until no message the window keeps carries the block; its bound is the window arithmetic, so it
# does not depend on how large the window is), then one real turn on the topic must carry the rule again.
c 05-fill fill_window '{}' 20
ck "$EV/05-fill.json" 'r["carriedInWindow"]==0 and r["added"]<=r["bound"] and r["start"]>0' "the carrying message is before the window start (the window is H as reported; added within the bound)"
say 05 "$ON"
ck "$EV/05-count.json" 'r["n"]==1' "after its message left the window: the rule block is injected again (the only one in the request)"
ck "$EV/05.json" 'r["reply"].upper().find("KUMQUAT")>=0' "after its message left the window: the reply follows the rule"
# 6. Switched off: kept in the list, never offered.
c 06-off rules_state '{"op":"disable","target":1}'
c 06-reset reset_chat '{}'
say 06 "$ON"
ck "$EV/06-count.json" 'r["n"]==0 and not r["rule"]' "switched off: no rule block in the request"
ck "$EV/06.json" 'r["reply"].upper().find("KUMQUAT")<0' "switched off: the reply does not follow the rule"
c 06-on rules_state '{"op":"enable","target":1}'
# 7. Settings, not memory: Erase memory writes the phrase back (the breaks index its vector), and the rule still fires.
c 07-reset reset_chat '{}'
c 07-erase timeline_erase '{}'
c 07-wait embed_backlog '{"wait":true,"timeout":30}' 40
c 07-index rules_state '{}'
ck "$EV/07-index.json" 'r["rules"][0]["id"] in r["topicIndex"]["texts"] and r["rules"][0]["id"] in r["topicIndex"]["vectors"]' "after Erase memory the phrase is indexed again"
say 07 "$ON"
ck "$EV/07-count.json" 'r["n"]==1' "after Erase memory the rule block is in the request"
ck "$EV/07.json" 'r["reply"].upper().find("KUMQUAT")>=0' "after Erase memory the rule is followed again"

# 8. Ordinary phrases (no rare name): a topic rule fires on-topic and stays quiet off-topic against the calibration timeline, and the check
# is recorded (context plan 4.13: topic-phrase rows added to the calibration set) in docs/ai/evidence/R01/calibration.json.
c 08-reset reset_chat '{}'
c 08-erase timeline_erase '{}'
c 08-seed timeline_seed "$(python3 -I scripts/fixtures/recall-seed.py seed)" 30
c 08-clear rules_state '{"op":"clear"}'
for spec in "my dog|Rule dog." "cooking dinner|Rule dinner." "my vacation plans|Rule vacation."; do
  c 08-add rules_state "$(python3 -I -c 'import json,sys; t=sys.argv[1].split("|"); print(json.dumps({"op":"add","text":t[1],"topic":t[0]}))' "$spec")"
done
c 08-embedded embed_backlog '{"wait":true,"timeout":30}' 40
c 08-rules rules_state '{}'
python3 -I - "$EV" <<'PY' > "$EV/08-utterances.txt"
import json
on={"my dog":["How is my dog doing today?","My dog keeps chewing the sofa, what should I do?","Which dog food is best for a puppy?"],
    "cooking dinner":["What should I cook for dinner tonight?","Give me an easy dinner recipe.","I am cooking dinner for four people."],
    "my vacation plans":["Where should I go on my vacation?","Help me plan my summer holiday trip.","What should I pack for my vacation?"]}
off=["What's the capital of Australia?","Tell me a joke.","What is the speed of light?","Good evening","Should I wear a coat today?","Who won the match last night?"]
print(json.dumps({"on":on,"off":off}))
PY
python3 -I - "$EV" <<'PY' || fail=1
import json,subprocess,sys
ev=sys.argv[1]
u=json.load(open(ev+"/08-utterances.txt"))
d=json.load(open(ev+"/08-rules.json")); rules=d.get("result",d)["rules"]
ids={r["topic"]:r["id"] for r in rules if r.get("topic")}
def probe(text):
    out=subprocess.run(["scripts/device.sh","cmd","recall_probe",json.dumps({"text":text})],capture_output=True,text=True).stdout
    j=json.loads(out); return j.get("result",j)
rows=[]; onOK=0; onN=0; offFire=0
for phrase,texts in u["on"].items():
    for t in texts:
        p=probe(t); fired=ids[phrase] in p.get("topicMatched",[]); onN+=1; onOK+=fired
        rows.append({"kind":"on","phrase":phrase,"text":t,"fired":fired,"matched":len(p.get("topicMatched",[])),"gap":p.get("topicGap")})
for t in u["off"]:
    p=probe(t); fired=len(p.get("topicMatched",[]))>0; offFire+=fired
    rows.append({"kind":"off","text":t,"fired":fired,"matched":len(p.get("topicMatched",[])),"gap":p.get("topicGap")})
summary={"phrases":list(ids),"onTopic":onN,"onTopicFired":onOK,"offTopic":len(u["off"]),"offTopicFired":offFire,"rows":rows}
json.dump(summary,open(ev+"/calibration.json","w"),indent=1)
ok=onOK==onN and offFire==0
print(("PASS " if ok else "FAIL ")+f"ordinary topic phrases: {onOK}/{onN} on-topic utterances fire their rule, {offFire}/{len(u['off'])} off-topic utterances fire any rule")
sys.exit(0 if ok else 1)
PY

# 9. The Rules tab sets a topic: the editor is a plain scroll view, so the text and the topic fields are both on screen for the harness; a rule added
# through the tab with a topic is a topic rule, and editing the topic away makes it an always-rule again (context plan 4.13).
c 09-clear rules_state '{"op":"clear"}'
c 09-open open_settings '{"tab":"rules"}'
ui() { for _ in $(seq 1 40); do scripts/device.sh cmd "$@" > "$EV/09-ui-last.json" 2>&1 && return 0; done; return 1; }
ui ui_action '{"id":"rule.new"}' && ui ui_set_text '{"id":"rule.text","text":"Mention the harbour."}' && ui ui_set_text '{"id":"rule.topic","text":"the harbour"}' && ui ui_action '{"id":"rule.save"}' || { echo "FAIL the tab could not reach the rule text and topic fields"; fail=1; }
c 09-added rules_state '{}'
ck "$EV/09-added.json" 'r["count"]==1 and r["rules"][0]["topic"]=="the harbour" and r["always"]==[] and len(r["topicRules"])==1' "a rule added in the tab with a topic is a topic rule"
ID9=$(python3 -I -c "import json; d=json.load(open('$EV/09-added.json')); print(d.get('result',d)['rules'][0]['id'])")
ui ui_action "{\"id\":\"rule.edit.$ID9\"}" && ui ui_set_text '{"id":"rule.topic","text":""}' && ui ui_action '{"id":"rule.save"}' || { echo "FAIL the tab could not clear the topic"; fail=1; }
c 09-edited rules_state '{}'
ck "$EV/09-edited.json" 'r["rules"][0]["topic"] is None and r["always"]==["Mention the harbour."]' "clearing the topic in the tab makes it an always-rule"
c 09-close close_settings '{}'
echo "R01b $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
