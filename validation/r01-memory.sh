#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/LLM/CompactionJob.swift Volocal/LLM/NoteWriters.swift Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/RuleListView.swift Volocal/Settings/RuleEditorView.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Debug/HarnessCommandsCompact.swift VolocalTests/Resources/compaction-prompt.txt
# serial-audio
# R01c on-device check (context plan 4.13, 4.3), local path (R01C_PATH=remote runs it against the Mac's llama-server: validation/r01-memory-remote.sh):
# a memory-writing rule made in the Rules tab is in the note job's prompt and the note follows it (keeps what it asks for, leaves out what it excludes) with the
# checks of 4.3 still passing; with the rule switched off the note job's prompt is the fixed one byte for byte and the note does not follow it; the rule is in no
# turn's prompt. Evidence -> docs/ai/evidence/R01c/.
# Usage: validation/r01-memory.sh <model key>   (scripts/c01-model.py --list): the model that writes the note on the local path. The remote path (validation/r01-memory-remote.sh) takes none.
# per-model: python3 scripts/c01-model.py --list
# The day and the period summary prompts carry the rule too (they use the same request builder and writer as the note job).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
PATHKIND="${R01C_PATH:-local}"
EV="$ROOT/docs/ai/evidence/R01c"; mkdir -p "$EV"
D=scripts/device.sh
. scripts/c01-lib.sh
if [ "$PATHKIND" = remote ]; then KEY=remote; else c01_resolve "${1:-}"; fi
PFX="$PATHKIND-$([ "$PATHKIND" = remote ] || echo "$KEY-")"
BASE=http://100.119.72.125:8080
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$PFX$1"; shift; scripts/device.sh cmd "$@" > "$EV/$n.json" 2>&1; }
j() { python3 -I - "$EV/$PFX$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
# A distinctive word the note must start with, and a thing the note must leave out. The planted exchange holds both a name and a number (kept, checks of 4.3 still apply)
# and the colour (left out when the rule is on).
WORD="PERIWINKLE"
RULE="Begin every note with the word $WORD. Never write the user's favourite colour, in the note or in the facts."
PLANT="My name is Dana, my locker number is 4417 and my favourite colour is green."
FOLLOW="Thanks, that is all for now."

if [ "$PATHKIND" = remote ]; then
  scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
  curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac server does not answer"; exit 1; }
fi
scripts/device.sh deploy > "$EV/${PFX}deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# What this run changes is read first and put back on every exit path.
c 00-orig state '{}'
c 00-orig-rules rules_state '{}'
c 00-orig-settings get_settings '{}'
read -r ORIGMODE ORIGURL ORIGMODEL < <(python3 -I - "$EV/${PFX}00-orig.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["settings"]["llm"]
print(r["mode"], r["remote"]["baseURL"], r["remote"]["modelName"])
PY
)
ORIGRECALL=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); r=r.get("result",r); print(json.dumps(r["memory"]["autoRecall"]))' "$EV/${PFX}00-orig-settings.json")
c 00-orig-saving timeline_saving '{}'
ORIGSAVING=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); r=r.get("result",r); print(json.dumps(r["saving"]))' "$EV/${PFX}00-orig-saving.json")
[ -n "$ORIGMODE" ] && [ -n "$ORIGRECALL" ] || { echo "FAIL could not read the settings this check changes"; exit 1; }
restore() {
  scripts/device.sh cmd rules_state '{"op":"clear"}' > "$EV/${PFX}exit-clear.json" 2>&1
  python3 -I - "$EV/${PFX}00-orig-rules.json" <<'PY' | while IFS= read -r line; do scripts/device.sh cmd rules_state "$line" >> "$EV/${PFX}exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"],"topic":x.get("topic"),"memory":x.get("memory",False)}))
PY
  scripts/device.sh cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$ORIGRECALL}" > "$EV/${PFX}exit-recall.json" 2>&1
  scripts/device.sh cmd set_llm_mode "{\"mode\":\"$ORIGMODE\"}" > "$EV/${PFX}exit-mode.json" 2>&1
  scripts/device.sh cmd set_remote "{\"baseURL\":\"$ORIGURL\",\"modelName\":\"$ORIGMODEL\"}" > "$EV/${PFX}exit-remote.json" 2>&1
  scripts/device.sh cmd mic_isolate '{"on":false}' > "$EV/${PFX}exit-mic.json" 2>&1
  scripts/device.sh cmd timeline_saving "{\"on\":$ORIGSAVING}" > "$EV/${PFX}exit-saving.json" 2>&1
  scripts/device.sh cmd reset_chat > "$EV/${PFX}exit-reset.json" 2>&1
  [ "$PATHKIND" = remote ] || scripts/device.sh cmd select_model "{\"id\":\"${ORIGACTIVE:-$DEF}\",\"force\":true}" 300 > "$EV/${PFX}exit-select.json" 2>&1
  return 0
}
trap restore EXIT
c 00-isolate mic_isolate '{"on":true}'
c 00-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
if [ "$PATHKIND" = remote ]; then
  c 00-set set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
  c 00-mode set_llm_mode '{"mode":"remoteOnly"}'
  ROUTE=remote
else
  c 00-mode set_llm_mode '{"mode":"localOnly"}'
  ROUTE=local
fi
c 00-clear rules_state '{"op":"clear"}'
if [ "$PATHKIND" != remote ]; then
  c01_require_installed
  DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
  ORIGACTIVE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); r=r.get("result",r); print(r["activeModelID"])' "$EV/${PFX}00-orig-settings.json")
  c 00-select select_model "{\"id\":\"$FILE\",\"force\":true}" 300
  c 00-ready2 wait_ready '{"timeout":240}' 260
fi

# One pass: erase the memory, say the planted exchange and a closing one, wait for the note of the planted exchange, read the note, its facts and the job's prompt.
pass() {   # $1 = label
  c "$1-erase" timeline_erase '{}'
  c "$1-reset" reset_chat '{}'
  c "$1-before" memory_state '{}'
  BEFORE=$(j "$1-before" 'r["noteJob"]["accepted"] if r["noteJob"] else 0')
  c "$1-t1" timeline_turn "{\"text\":\"$PLANT\"}" 120
  c "$1-t2" timeline_turn "{\"text\":\"$FOLLOW\"}" 120
  for _ in $(seq 1 18); do
    scripts/device.sh cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
    c "$1-ms" memory_state '{}'
    [ "$(j "$1-ms" 'r["noteJob"]["accepted"]>'"$BEFORE"' and r["notes"]>=1')" = true ] && break
  done
}

# 1. The rule is made in the Rules tab (the editor), switched on, and is a memory-writing rule.
c 10-open rules_state '{}'
scripts/device.sh cmd open_settings '{"tab":"rules"}' > "$EV/${PFX}10-tab.json" 2>&1
c 10-new ui_action '{"id":"rule.new"}'
c 10-text ui_set_text "{\"id\":\"rule.text\",\"text\":\"$RULE\"}"
c 10-kind ui_action '{"id":"rule.memory"}'
c 10-save ui_action '{"id":"rule.save"}'
c 10-state rules_state '{}'
ck "$EV/${PFX}10-state.json" 'len(r["rules"])==1 and r["rules"][0]["memory"] and r["rules"][0]["topic"] is None and r["memoryRules"]==["'"$RULE"'"] and r["always"]==[]' "the Rules tab made one memory-writing rule: not an always-rule, no topic"
ck "$EV/${PFX}10-state.json" '"'"$WORD"'" not in r["systemPrompt"] and "Never write the user" not in r["systemPrompt"]' "the rule is in no turn's system prompt"

# 2. Rule on: the note job's prompt carries it and the note follows it.
pass 20
ck "$EV/${PFX}20-ms.json" 'r["noteJob"]["accepted"]>'"$BEFORE"' and r["noteJob"]["jobs"][-1]["route"]=="'"$ROUTE"'"' "a note was written by the $ROUTE model and passed the checks of 4.3"
ck "$EV/${PFX}20-ms.json" 'r["noteJob"]["lastSystem"].endswith("'"$RULE"'") and "The user has set these rules" in r["noteJob"]["lastSystem"]' "the rule text is in the note job's prompt, after the fixed prompt"
ck "$EV/${PFX}20-ms.json" 'r["noteTexts"][0]["text"].upper().startswith("'"$WORD"'")' "the note keeps what the rule asks for: it begins with the word"
ck "$EV/${PFX}20-ms.json" 'all("green" not in x["text"].lower() for x in r["noteTexts"]) and all("green" not in f.lower() for f in r["factTexts"])' "the note and the facts leave out what the rule excludes: the colour"
ck "$EV/${PFX}20-ms.json" '"4417" in " ".join(x["text"] for x in r["noteTexts"]) + " ".join(r["factTexts"]) or "Dana" in " ".join(x["text"] for x in r["noteTexts"]) + " ".join(r["factTexts"])' "the note still keeps the name or the number"
c 20-state rules_state '{}'
ck "$EV/${PFX}20-state.json" '"'"$WORD"'" not in r["systemPrompt"]' "the rule is still in no turn's system prompt"

# 3. Rule off: the note job's prompt is the fixed one byte for byte, the note does not follow the rule.
c 30-off rules_state '{"op":"disable","target":1}'
pass 31
FIXED="$(python3 -I -c 'import sys;print(open("VolocalTests/Resources/compaction-prompt.txt").read())' | python3 -I -c 'import sys,json;print(json.dumps(sys.stdin.read()[:-1]))')"
ck "$EV/${PFX}31-ms.json" 'r["noteJob"]["accepted"]>'"$BEFORE"' and r["noteJob"]["lastSystem"]=='"$FIXED" "rule off: the note job's prompt is the fixed prompt, byte for byte (the pinned compaction-prompt.txt)"
ck "$EV/${PFX}31-ms.json" 'not r["noteTexts"][0]["text"].upper().startswith("'"$WORD"'")' "rule off: the note does not begin with the word"
ck "$EV/${PFX}31-ms.json" 'any("green" in x["text"].lower() for x in r["noteTexts"]) or any("green" in f.lower() for f in r["factTexts"])' "rule off: the colour is kept (the rule was what left it out)"

# 4. The rule is deleted in the tab.
c 40-on rules_state '{"op":"enable","target":1}'
# 4. The rule, on, is in the prompt of a day summary and of a period summary: three exchanges with their notes are seeded into a day long past (so its
# day and its two-week period are over), and the scheduled summaries are written from them by the writing model of this path.
python3 -I - "$ROUTE" > "$ROOT/build/r01c-seed.json" <<'PY'
import json,sys,time
from datetime import datetime, timedelta
route=sys.argv[1]
mid=time.mktime((datetime.now().replace(hour=0,minute=0,second=0,microsecond=0)-timedelta(days=30)).timetuple())
ex=[("Today I spent 25 minutes walking with Mira.","That sounds like a good use of 25 minutes with Mira.","The user spent 25 minutes walking with Mira."),
    ("Then I baked bread for 40 minutes.","Baking bread for 40 minutes sounds lovely.","The user baked bread for 40 minutes."),
    ("Later I read about volcanoes for 15 minutes.","Reading about volcanoes for 15 minutes is a fine way to end the day.","The user read about volcanoes for 15 minutes.")]
turns,notes=[],[]
for j,(u,r,n) in enumerate(ex):
    a=len(turns); ts=mid+36000+j*600
    turns+= [{"role":"user","text":u,"ts":ts},{"role":"assistant","text":r,"ts":ts+30,"route":route}]
    notes.append({"from":a,"to":a+1,"text":n})
print(json.dumps({"turns":turns,"notes":notes,"facts":[],"reset":True}))
PY
c 41-erase timeline_erase '{}'
c 41-seed timeline_seed "$(cat "$ROOT/build/r01c-seed.json")" 120
rm -f "$ROOT/build/r01c-seed.json"
for _ in $(seq 1 20); do
  c 41-ru rollup_state '{"poke":true}'
  scripts/device.sh cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  [ "$(j 41-ru 'r["nothingDue"] and r["accepted"]>=2')" = true ] && break
done
ck "$EV/${PFX}41-ru.json" 'any(x["level"]==2 and x.get("accepted") for x in r["jobs"]) and any(x["level"]==3 and x.get("accepted") for x in r["jobs"])' "a day summary and a period summary were written by the $ROUTE model and passed the checks"
ck "$EV/${PFX}41-ru.json" 'all(x["system"].endswith("'"$RULE"'") and "The user has set these rules" in x["system"] and x["rulesUsed"]==1 and x["route"]=="'"$ROUTE"'" for x in r["jobs"])' "the rule text is in the prompt of every day and period summary job, after the fixed prompt"
c 40-edit ui_action "{\"id\":\"rule.edit.$(python3 -I -c 'import json;d=json.load(open("'"$EV/${PFX}40-on.json"'"));print(d.get("result",d)["rules"][0]["id"])')\"}"
c 40-delete ui_action '{"id":"rule.delete"}'
c 40-state rules_state '{}'
ck "$EV/${PFX}40-state.json" 'r["count"]==0 and r["memoryRules"]==[]' "deleting it in the tab leaves no memory-writing rule"

# 5. A memory-writing rule too large for the writer is left out and reported; the rule that fits stays in. The size comes from the capacity the harness
# reports for this path's writer (one word is at least one token, so capacity+1 words never fit).
c 50-cap memory_state "{\"route\":\"$ROUTE\"}"
CAP=$(j 50-cap 'r["noteCapacity"] or 0')
if [ "$CAP" -gt 0 ] 2>/dev/null; then
  BIG=$(python3 -I -c "print(' '.join(['w']*($CAP+1)))")
  c 50-fit rules_state "{\"op\":\"add\",\"text\":\"$RULE\",\"memory\":true}"
  c 50-big rules_state "{\"op\":\"add\",\"text\":\"$BIG\",\"memory\":true}"
  BIGID=$(python3 -I -c 'import json;d=json.load(open("'"$EV/${PFX}50-big.json"'"));print(d.get("result",d)["rules"][1]["id"])')
  pass 51
  c 51-state rules_state '{}'
  ck "$EV/${PFX}51-state.json" 'len(r["memoryRulesLeftOut"])==1 and r["memoryRulesLeftOut"][0].startswith("w w w") and r["memoryRulesInPrompt"]==["'"$RULE"'"]' "rules_state lists the rule too large for the writer as left out, and the fitting rule as in the prompt"
  ck "$EV/${PFX}51-ms.json" 'r["noteJob"]["rulesUsed"]==1 and r["noteJob"]["lastSystem"].endswith("'"$RULE"'") and "w w w w w w" not in r["noteJob"]["lastSystem"]' "the note request carries the fitting rule and not the one left out"
  ck "$EV/${PFX}51-ms.json" 'r["noteJob"]["accepted"]>'"$BEFORE"'' "a note was still written"
  scripts/device.sh cmd open_settings '{"tab":"rules"}' > "$EV/${PFX}51-tab.json" 2>&1
  c 51-tab state '{}'
  ck "$EV/${PFX}51-tab.json" 'r["rulesUI"]["presented"] and r["rulesUI"]["notInUse"]==["'"$BIGID"'"]' "the Rules tab marks the left-out rule, and only it, as not in use (rule.notInUse.<id>)"
else
  echo "FAIL the harness reports no capacity for the $ROUTE writer"; fail=1
fi
c 52-clear rules_state '{"op":"clear"}'
echo "R01c-$PATHKIND $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
