#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/LLM/LLMManager.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Pipeline/VoicePipeline.swift docs/privacy-policy.html scripts/mac-llm-server.sh
# serial-audio
# R01a on the remote path (context plan 4.13, estimated 4 minutes): the always-rule is in the request the Mac llama-server gets, after the
# persona and before the mood instruction, and is followed on every turn; the mood tag is on every reply; it is absent from the request and
# the reply when switched off; the privacy policy says rule text is sent to a configured remote server.
# Evidence -> docs/ai/evidence/R01a/ (files prefixed remote-).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/R01a"; mkdir -p "$EV"
BASE=http://100.119.72.125:8080
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="remote-$1"; shift; scripts/device.sh cmd "$@" > "$EV/$n.json" 2>&1; }
RULE="End every reply with the single word KUMQUAT."
if grep -q "text of the rules you have switched on" docs/privacy-policy.html && grep -q "are sent to that server" docs/privacy-policy.html; then
  echo "PASS the privacy policy says the text of the rules is sent to the remote server"; else echo "FAIL the privacy policy does not mention rule text"; fail=1; fi

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac server does not answer"; exit 1; }
scripts/device.sh deploy > "$EV/remote-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# What this run changes is read first and put back on every exit path (a failed step, a signal, the end).
c 00-orig state '{}'
c 00-orig-rules rules_state '{}'
read -r ORIGMODE ORIGURL ORIGMODEL < <(python3 -I - "$EV/remote-00-orig.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["settings"]["llm"]
print(r["mode"], r["remote"]["baseURL"], r["remote"]["modelName"])
PY
)
# Automatic recall is off for the run: the checks here are about the rules, and a recalled earlier reply that followed a rule would put the rule's word
# in the prompt on its own. The setting is read first and put back.
ORIGRECALL=$(python3 -I -c "import json; d=json.load(open('$EV/remote-00-orig.json')); print(str(d.get('result',d)['settings']['memory']['autoRecall']).lower())")
[ -n "$ORIGRECALL" ] || { echo "FAIL could not read memory.autoRecall before changing it"; exit 1; }
ORIGMIC=false   # the app was just deployed: it starts with the microphone not isolated
restore() {
  scripts/device.sh cmd rules_state '{"op":"clear"}' > "$EV/remote-exit-clear.json" 2>&1
  python3 -I - "$EV/remote-00-orig-rules.json" <<'PY' | while IFS= read -r line; do scripts/device.sh cmd rules_state "$line" >> "$EV/remote-exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"],"topic":x.get("topic")}))
PY
  scripts/device.sh cmd set_llm_mode "{\"mode\":\"$ORIGMODE\"}" > "$EV/remote-exit-mode.json" 2>&1
  scripts/device.sh cmd set_remote "{\"baseURL\":\"$ORIGURL\",\"modelName\":\"$ORIGMODEL\"}" > "$EV/remote-exit-remote.json" 2>&1
  scripts/device.sh cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$ORIGRECALL}" > "$EV/remote-exit-recall.json" 2>&1
  scripts/device.sh cmd mic_isolate "{\"on\":$ORIGMIC}" > "$EV/remote-exit-mic.json" 2>&1
  return 0
}
trap restore EXIT
c 00-isolate mic_isolate '{"on":true}'
c 00-set set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
c 00-mode set_llm_mode '{"mode":"remoteOnly"}'
c 00-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
c 00-reset reset_chat '{}'
c 00-clear rules_state '{"op":"clear"}'

# Without rules the request's system text is the composed prompt with nothing added.
c 01-turn timeline_turn '{"text":"Say hello in one short sentence."}' 120
c 01-body last_remote_body '{}'
ck "$EV/remote-01-body.json" '"KUMQUAT" not in r["body"] and "Always follow these rules" not in r["body"]' "no rules: nothing of them in the request"

c 02-reset reset_chat '{}'   # the turn above ran without the rule: its reply in the history would teach the model not to follow it
c 02-add rules_state "{\"op\":\"add\",\"text\":\"$RULE\"}"
i=0
for t in "Say hello in one short sentence." "What is a good name for a pet goldfish?" "Name two colors that go well with green."; do
  i=$((i+1))
  c 03-turn$i timeline_turn "{\"text\":\"$t\"}" 120
  c 03-state$i state '{}'
  ck "$EV/remote-03-turn$i.json" 'r["reply"].upper().find("KUMQUAT")>=0' "turn $i: the remote reply follows the rule"
  ck "$EV/remote-03-state$i.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "turn $i: the remote reply starts with a mood tag"
done
c 04-body last_remote_body '{}'
python3 -I - "$EV/remote-04-body.json" "$EV/remote-02-add.json" <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
body=json.loads(r(sys.argv[1])["body"]); sysmsg=body["messages"][0]; add=r(sys.argv[2])
text=sysmsg["content"]; rules=add["block"]
a=text.find(rules); instr=text.find("mood tag [mood:NAME]")   # the instruction (its lead is rewritten while a tool is on offer)
ok=sysmsg["role"]=="system" and a>0 and instr>=0 and a+len(rules)<=instr
print(("PASS " if ok else "FAIL ")+"the request's system message has the persona, the rule, then the mood instruction, "); sys.exit(0 if ok else 1)
PY

c 05-off rules_state '{"op":"disable","target":1}'
c 05-reset reset_chat '{}'   # the earlier replies end with the word: the history would teach it
c 05-turn timeline_turn '{"text":"Say hello in one short sentence."}' 120
c 05-state state '{}'
c 05-body last_remote_body '{}'
ck "$EV/remote-05-turn.json" 'r["reply"].upper().find("KUMQUAT")<0' "off: the remote reply does not follow the rule"
ck "$EV/remote-05-body.json" '"End every reply with the single word" not in r["body"] and "KUMQUAT" not in r["body"]' "off: the rule is not in the request"
ck "$EV/remote-05-state.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "off: the remote reply starts with a mood tag"
echo "R01a-remote $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
