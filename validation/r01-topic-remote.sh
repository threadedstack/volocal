#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/Memory/TimelineTopics.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineStore.swift Volocal/Memory/TimelineRecorder.swift Volocal/Memory/RecallBlock.swift Volocal/Memory/TimelineTypes.swift Volocal/Models/ConversationModel.swift Volocal/LLM/LLMBackend.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/IdleWork.swift Volocal/Settings/RuleListView.swift Volocal/Settings/RuleEditorView.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Debug/HarnessCommandsSearch.swift
# serial-audio
# R01b on the remote path (context plan 4.13, estimated 4 minutes): a topic rule is in the request the Mac llama-server gets, in the newest user message, for a message about its topic only, once per window, followed, absent off-topic and when switched off, and again after Erase memory; the mood tag is on every reply.
# Evidence -> docs/ai/evidence/R01/ (files prefixed remote-).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/R01"; mkdir -p "$EV"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="remote-$1"; shift; scripts/device.sh cmd "$@" > "$EV/$n.json" 2>&1; }
# A name the search model splits into several word pieces: the term-kind rule decides, which a single topic phrase needs (the gap statistic needs two rows).
TOPIC="Zbigniew the beagle"
RULE="End every reply with the single word KUMQUAT."
ON="Tell me about Zbigniew in one short sentence."
ON2="What does Zbigniew like to eat?"
OFF="Say hello in one short sentence."
BASE=http://100.119.72.125:8080
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac server does not answer"; exit 1; }
scripts/device.sh deploy > "$EV/remote-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# What this run changes is read first and put back on every exit path.
c 00-orig state '{}'
c 00-orig-rules rules_state '{}'
c 00-orig-settings get_settings '{}'
read -r ORIGMODE ORIGURL ORIGMODEL < <(python3 -I - "$EV/remote-00-orig.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["settings"]["llm"]
print(r["mode"], r["remote"]["baseURL"], r["remote"]["modelName"])
PY
)
ORIGRECALL=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); r=r.get("result",r); print(json.dumps(r["memory"]["autoRecall"]))' "$EV/remote-00-orig-settings.json")
[ -n "$ORIGMODE" ] && [ -n "$ORIGRECALL" ] || { echo FAIL "could not read the settings this check changes"; exit 1; }
ORIGMIC=false   # the app was just deployed: it starts with the microphone not isolated
restore() {
  scripts/device.sh cmd rules_state '{"op":"clear"}' > "$EV/remote-exit-clear.json" 2>&1
  python3 -I - "$EV/remote-00-orig-rules.json" <<'PY' | while IFS= read -r line; do scripts/device.sh cmd rules_state "$line" >> "$EV/remote-exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"],"topic":x.get("topic")}))
PY
  scripts/device.sh cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$ORIGRECALL}" > "$EV/remote-exit-recall.json" 2>&1
  scripts/device.sh cmd set_llm_mode "{\"mode\":\"$ORIGMODE\"}" > "$EV/remote-exit-mode.json" 2>&1
  scripts/device.sh cmd set_remote "{\"baseURL\":\"$ORIGURL\",\"modelName\":\"$ORIGMODEL\"}" > "$EV/remote-exit-remote.json" 2>&1
  scripts/device.sh cmd mic_isolate "{\"on\":$ORIGMIC}" > "$EV/remote-exit-mic.json" 2>&1
  return 0
}
trap restore EXIT
c 00-isolate mic_isolate '{"on":true}'
c 00-set set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
c 00-mode set_llm_mode '{"mode":"remoteOnly"}'
# The rule rides with the gate, not with the Memory tab's recall switch: recall is off for this check.
c 00-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
c 00-model embed_model '{"action":"state"}'
if ! python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["result"]["model"]["state"]=="ready" else 1)' "$EV/remote-00-model.json"; then
  c 00-download embed_model '{"action":"download"}' 200
fi
c 00-loaded embed_model '{"action":"load"}' 60
ck "$EV/remote-00-loaded.json" 'r["model"]["state"]=="ready"' "the search model is on the phone"
c 00-reset reset_chat '{}'
c 00-clear rules_state '{"op":"clear"}'

# 1. A topic rule: stored with its phrase, indexed as a row of its own kind (text and vector), not an always-rule.
c 01-add rules_state "$(python3 -I -c 'import json,sys; print(json.dumps({"op":"add","text":sys.argv[1],"topic":sys.argv[2]}))' "$RULE" "$TOPIC")"
c 01-index rules_state '{"op":"index"}' 60
ck "$EV/remote-01-index.json" 'r["count"]==1 and r["always"]==[] and r["topicRules"][0]["topic"]=="'"$TOPIC"'" and r["rules"][0]["topic"]=="'"$TOPIC"'"' "the rule is stored with its topic and is not an always-rule"
ck "$EV/remote-01-index.json" 'r["rules"][0]["id"] in r["topicIndex"]["texts"] and r["rules"][0]["id"] in r["topicIndex"]["vectors"]' "the phrase is indexed: a text row and a vector"
ck "$EV/remote-01-index.json" 'r["budget"]["rul"]==0' "a topic rule is not in the system prompt: rul is 0"

# 2. On the topic: the rule is in the request, the reply follows it, the mood tag is there; the rule is not in the transcript.
c 02-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$ON")" 120
c 02-state state '{}'
c 02-rules rules_state '{}'
c 02-body last_remote_body '{}'
python3 -I - "$EV/remote-02-body.json" "$EV/remote-01-index.json" 1 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("02: the request carries the rule block once, in a user message" if want else "02: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
ck "$EV/remote-02-turn.json" 'r["reply"].upper().find("KUMQUAT")>=0' "on the topic: the reply follows the rule"
ck "$EV/remote-02-state.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "on the topic: the reply starts with a mood tag"
# 3. Once per window: its text is still in a message of the window, so the next turn on the topic does not carry it again.
c 03-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$ON2")" 120
c 03-body last_remote_body '{}'
python3 -I - "$EV/remote-03-body.json" "$EV/remote-01-index.json" 2 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("03: the request carries the rule block once, in a user message" if want else "03: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
# 4. Off the topic (after Reset chat, so the rule's message is no longer in the window): nothing is added and the reply does not follow it.
c 04-reset reset_chat '{}'
c 04-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$OFF")" 120
c 04-state state '{}'
c 04-body last_remote_body '{}'
python3 -I - "$EV/remote-04-body.json" "$EV/remote-01-index.json" 0 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("04: the request carries the rule block once, in a user message" if want else "04: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
ck "$EV/remote-04-turn.json" 'r["reply"].upper().find("KUMQUAT")<0' "off the topic: the reply does not follow the rule"
ck "$EV/remote-04-state.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "off the topic: the reply starts with a mood tag"
# 5. Injected again once its message has left the window (Reset chat started a new window).
c 05-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$ON")" 120
c 05-body last_remote_body '{}'
python3 -I - "$EV/remote-05-body.json" "$EV/remote-01-index.json" 1 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("05: the request carries the rule block once, in a user message" if want else "05: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
ck "$EV/remote-05-turn.json" 'r["reply"].upper().find("KUMQUAT")>=0' "after the window moved on: injected and followed again"
# 6. Switched off: kept in the list, never offered.
c 06-off rules_state '{"op":"disable","target":1}'
c 06-reset reset_chat '{}'
c 06-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$ON")" 120
c 06-body last_remote_body '{}'
python3 -I - "$EV/remote-06-body.json" "$EV/remote-01-index.json" 0 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("06: the request carries the rule block once, in a user message" if want else "06: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
ck "$EV/remote-06-turn.json" 'r["reply"].upper().find("KUMQUAT")<0' "switched off: the reply does not follow the rule"
c 06-on rules_state '{"op":"enable","target":1}'
# 7. Settings, not memory: Erase memory writes the phrase back, and the rule still fires.
c 07-reset reset_chat '{}'
c 07-erase timeline_erase '{}'
c 07-index rules_state '{"op":"index"}' 60
ck "$EV/remote-07-index.json" 'r["rules"][0]["id"] in r["topicIndex"]["texts"] and r["rules"][0]["id"] in r["topicIndex"]["vectors"]' "after Erase memory the phrase is indexed again"
c 07-turn timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$ON")" 120
c 07-body last_remote_body '{}'
python3 -I - "$EV/remote-07-body.json" "$EV/remote-01-index.json" 1 <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); head=r(sys.argv[2])["topicHeader"]; want=sys.argv[3]!="0"
def flat(c): return c if isinstance(c,str) else "".join(x.get("text","") for x in c)
users=[flat(m["content"]) for m in body["messages"] if m["role"]=="user"]; text=users[-1] if users else ""
n=sum(u.count(head) for u in users)
sysm=body["messages"][0]["content"]
ok=(n==1 and (text.startswith(head) if sys.argv[3]=="1" else head not in text) and "KUMQUAT" in "".join(users) and "KUMQUAT" not in sysm) if want else (n==0 and "KUMQUAT" not in "".join(users))
print(("PASS " if ok else "FAIL ")+("07: the request carries the rule block once, in a user message" if want else "07: the request carries no rule block")); sys.exit(0 if ok else 1)
PY
ck "$EV/remote-07-turn.json" 'r["reply"].upper().find("KUMQUAT")>=0' "after Erase memory the rule is followed again"
echo "R01b-remote $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
