#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/Settings/RuleListView.swift Volocal/Settings/RuleEditorView.swift Volocal/Settings/SettingsTab.swift Volocal/Settings/SettingsRootView.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/PromptAssembly.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsTimeline.swift
# serial-audio
# R01a on-device check (context plan 4.13, estimated 5 minutes): an always-rule (a distinctive instruction) is followed on every
# turn on the local model, the mood tag is on every reply, `rul` is measured and H follows it, the prompt carries the rule after the
# persona and before the mood instruction, the rule is absent when switched off, it survives Reset chat and Erase memory, and the
# Rules tab drives the same store (add, reorder, switch, edit, delete).
# Evidence -> docs/ai/evidence/R01a/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/R01a"; mkdir -p "$EV"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; scripts/device.sh cmd "$@" > "$EV/$n.json" 2>&1; }
ARITH='r["budget"]["H"]==max(0,r["budget"]["n"]-r["budget"]["sys"]-r["budget"]["rul"]-r["budget"]["tools"]-r["budget"]["mem"]-r["budget"]["rec"]-r["budget"]["R"]-r["budget"]["T"])'
RULE="End every reply with the single word KUMQUAT."

scripts/device.sh deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# What this run changes is read first and put back on every exit path (a failed step, a signal, the end).
c 00-orig state '{}'
c 00-orig-rules rules_state '{}'
read -r ORIGMODE ORIGURL ORIGMODEL < <(python3 -I - "$EV/00-orig.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["settings"]["llm"]
print(r["mode"], r["remote"]["baseURL"], r["remote"]["modelName"])
PY
)
# Automatic recall is off for the run: the checks here are about the rules, and a recalled earlier reply that followed a rule would put the rule's word
# in the prompt on its own. The setting is read first and put back.
ORIGRECALL=$(python3 -I -c "import json; d=json.load(open('$EV/00-orig.json')); print(str(d.get('result',d)['settings']['memory']['autoRecall']).lower())")
[ -n "$ORIGRECALL" ] || { echo "FAIL could not read memory.autoRecall before changing it"; exit 1; }
ORIGMIC=false   # the app was just deployed: it starts with the microphone not isolated
restore() {
  scripts/device.sh cmd rules_state '{"op":"clear"}' > "$EV/exit-clear.json" 2>&1
  python3 -I - "$EV/00-orig-rules.json" <<'PY' | while IFS= read -r line; do scripts/device.sh cmd rules_state "$line" >> "$EV/exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"],"topic":x.get("topic")}))
PY
  scripts/device.sh cmd set_llm_mode "{\"mode\":\"$ORIGMODE\"}" > "$EV/exit-mode.json" 2>&1
  scripts/device.sh cmd set_remote "{\"baseURL\":\"$ORIGURL\",\"modelName\":\"$ORIGMODEL\"}" > "$EV/exit-remote.json" 2>&1
  scripts/device.sh cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$ORIGRECALL}" > "$EV/exit-recall.json" 2>&1
  scripts/device.sh cmd mic_isolate "{\"on\":$ORIGMIC}" > "$EV/exit-mic.json" 2>&1
  return 0
}
trap restore EXIT
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
c 00-reset reset_chat '{}'
c 00-default set_persona '{"name":"Default"}'
c 00-clear rules_state '{"op":"clear"}'
ck "$EV/00-clear.json" 'r["count"]==0 and r["block"]==""' "no rules: the block is empty"
ck "$EV/00-clear.json" "r['budget']['rul']==0 and $ARITH" "no rules: rul is 0 and H equals the arithmetic"
python3 -I - "$EV/00-clear.json" > "$EV/baseline.txt" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); r=r.get("result",r); print(r["budget"]["H"], r["budget"]["sys"])
PY
read -r H0 SYS0 < "$EV/baseline.txt"

# 1. An always-rule: in the prompt after the persona and before the instruction, rul measured, H lower by it.
c 01-add rules_state "{\"op\":\"add\",\"text\":\"$RULE\"}"
ck "$EV/01-add.json" 'r["count"]==1 and r["always"]==["'"$RULE"'"]' "the rule is stored and is an always-rule that is on"
ck "$EV/01-add.json" 'r["budget"]["rul"]>0 and r["budget"]["measured"]' "rul is measured with the loaded tokenizer"
ck "$EV/01-add.json" "$ARITH" "H equals n - sys - rul - tools - mem - rec - R - T with the rule on"
ck "$EV/01-add.json" "r['budget']['sys']==$SYS0 and r['budget']['H']<$H0" "sys is unchanged and H is lower"
ck "$EV/01-add.json" 'r["systemPrompt"].find(r["block"])>0 and r["systemPrompt"].endswith(r["systemPrompt"][r["systemPrompt"].find(r["block"])+len(r["block"]):]) and "[mood:" in r["systemPrompt"][r["systemPrompt"].find(r["block"])+len(r["block"]):]' "the composed system prompt (the remote path's) has the rules after the persona and the mood instruction after them"

# 2. Followed on every turn, the mood tag on every reply, the rule in the prompt the model read.
i=0
for t in "Say hello in one short sentence." "What is a good name for a pet goldfish?" "Name two colors that go well with green."; do
  i=$((i+1))
  c 02-turn$i timeline_turn "{\"text\":\"$t\"}" 120
  c 02-state$i state '{}'
  ck "$EV/02-turn$i.json" 'r["reply"].upper().find("KUMQUAT")>=0' "turn $i: the reply follows the rule"
  ck "$EV/02-state$i.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "turn $i: the reply starts with a mood tag"
done
c 02-prompt last_prompt '{}'
python3 -I - "$EV/02-prompt.json" "$EV/01-add.json" <<'PY' || fail=1
import json,sys
def r(p): d=json.load(open(p)); return d.get("result",d)
prompt=r(sys.argv[1])["lastPrompt"]; s=r(sys.argv[2]); side=s["localPersonaSide"]
a=prompt.find(side); instr=prompt.find("mood tag [mood:NAME]")   # the instruction (its lead is rewritten while a tool is on offer)
ok=a>=0 and instr>=0 and side.endswith(s["block"]) and a+len(side)<=instr
print(("PASS " if ok else "FAIL ")+"the prompt the model read has the persona, the rule, then the mood instruction"); sys.exit(0 if ok else 1)
PY

# 3. Switched off: absent from the prompt and the reply, rul 0, the mood tag still there.
c 03-off rules_state '{"op":"disable","target":1}'
ck "$EV/03-off.json" 'r["count"]==1 and r["always"]==[] and r["block"]=="" and r["budget"]["rul"]==0' "off: kept in the list, no block, rul is 0"
c 03-erase timeline_erase '{}'   # the notes of the earlier replies would carry the word too
c 03-reset reset_chat '{}'   # the earlier replies end with the word: the history would teach it
c 03-turn timeline_turn '{"text":"Say hello in one short sentence."}' 120
c 03-state state '{}'
c 03-prompt last_prompt '{}'
ck "$EV/03-turn.json" 'r["reply"].upper().find("KUMQUAT")<0' "off: the reply does not follow the rule"
ck "$EV/03-prompt.json" '"End every reply with the single word" not in r["lastPrompt"] and "KUMQUAT" not in r["lastPrompt"]' "off: the rule is not in the prompt"
ck "$EV/03-state.json" 'r["pipeline"]["lastAssistantRaw"].lstrip().lower().startswith("[mood:")' "off: the reply starts with a mood tag"

# 4. Settings, not memory: Reset chat and Erase memory leave the rules alone.
c 04-on rules_state '{"op":"enable","target":1}'
c 04-reset reset_chat '{}'
c 04-erase timeline_erase '{}'
c 04-after rules_state '{}'
ck "$EV/04-after.json" 'r["count"]==1 and r["rules"][0]["enabled"] and r["rules"][0]["text"]=="'"$RULE"'" and r["budget"]["rul"]>0' "the rule is on after Reset chat and Erase memory"

# 5. The Rules tab drives the same store.
c 05-open open_settings '{"tab":"rules"}'
for _ in $(seq 1 40); do c 05-ui state '{}'; python3 -I - "$EV/05-ui.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["rulesUI"]["presented"] else 1)
PY
done
ck "$EV/05-ui.json" 'r["rulesUI"]["presented"]' "the Rules tab is open"
# A control registers when its view appears: retry until the command is accepted.
ui() { for _ in $(seq 1 40); do scripts/device.sh cmd "$@" > "$EV/ui-last.json" 2>&1 && return 0; done; return 1; }
ui ui_action '{"id":"rule.new"}' && ui ui_set_text '{"id":"rule.text","text":"Never mention the weather."}' && ui ui_action '{"id":"rule.save"}'
c 05-added rules_state '{}'
ck "$EV/05-added.json" 'r["count"]==2 and r["rules"][1]["text"]=="Never mention the weather."' "a rule added in the tab is in the store, last"
ID2=$(python3 -I -c "import json; d=json.load(open('$EV/05-added.json')); print(d.get('result',d)['rules'][1]['id'])")
ui ui_action "{\"id\":\"rule.up.$ID2\"}"
c 05-up rules_state '{}'
ck "$EV/05-up.json" 'r["rules"][0]["text"]=="Never mention the weather." and r["always"][0]=="Never mention the weather."' "move up reorders the store and the prompt's order"
ui ui_action "{\"id\":\"rule.toggle.$ID2\"}"
c 05-toggle rules_state '{}'
ck "$EV/05-toggle.json" 'not r["rules"][0]["enabled"] and r["always"]==["'"$RULE"'"]' "the switch turns it off and out of the prompt"
ui ui_action "{\"id\":\"rule.edit.$ID2\"}" && ui ui_set_text '{"id":"rule.text","text":"Never mention the weather or the news."}' && ui ui_action '{"id":"rule.save"}'
c 05-edit rules_state '{}'
ck "$EV/05-edit.json" 'r["rules"][0]["text"]=="Never mention the weather or the news."' "an edit in the tab is saved"
ui ui_action '{"id":"rule.delete"}'
c 05-del rules_state '{}'
ck "$EV/05-del.json" 'r["count"]==1 and r["rules"][0]["text"]=="'"$RULE"'"' "delete in the tab removes it"
echo "R01a $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
