#!/usr/bin/env bash
# covers: validation/c03-prompt-baseline.json VolocalTests/Resources/calculate-tool-section.txt VolocalTests/Resources/memory-tool-lead.txt Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/RemoteUsage.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/ChatTemplates.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/BrainSettingsModel.swift Volocal/Settings/BrainSettingsView.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsRules.swift Volocal/Persona
# serial-audio
# C03 part 1 on-device check. The prompts the model reads are unchanged: a short seeded conversation (two exchanges and one fixed question,
# nothing for the fitter to cut) and a tool-bearing prompt; each rendered prompt's sha256 and length equal the baseline produced by the same steps on
# main's build. Since T04 the memory tool is always on offer (plan 4.11), and since K05 `knowledge_search` is too, and `calculate` too, so the short prompt carries their tool section: that section is cut out
# (from the system block's start through `</IMPORTANT>` and the blank line after it) and what is left equals main's short prompt byte for byte;
# the section itself must offer `search_memory`, `knowledge_search` and `calculate` and nothing else. The fitter is proven separately: a seeded conversation that fills the window AND makes
# it drop turns (a user override of 1024 tokens and a reply setting that leaves room for the persona, the tool section and a few turns; the camera is
# off, so the turn is one pass with no call and no result). Main's figure for the old fitter case (640-token reply, no tool section) is kept in the baseline
# file as `_before_t04_full-override` (not compared: no tool section was on offer when it was made). Also: `budget_state` equals the arithmetic
# H = n - sys - rul - tools - mem - rec - R - T at both sizes; every turn's rows carry meta.tokens and a turn tokenises no text the window
# already holds; the Brain tab's line shows the terms; the remote window follows the user's value and then the local n.
#   The baseline (validation/c03-prompt-baseline.json) is committed evidence made once by scripts/c03-baseline.sh from the pinned pre-C03
#   commit 4dfb9eef (the last commit before C03 part 1, no ContextBudget.swift). This check only asserts it exists, that its `_commit` is that
#   commit and an ancestor of main, and then compares the lane's prompts with it. The prompts compared are `short` (two seeded exchanges at the
#   automatic size, one fixed question) and `tools` (`tool_pass`), both at the automatic size and with the camera, rules and mood prefill off.
# What main exposes for this: `seed_history` (user and assistant messages, no tool steps), `timeline_turn`, `set_setting` (camera.mode), `state` (llm.prefix.historyKept),
# `last_prompt` and `tool_pass` (a tool-bearing prompt). It has no command that seeds a tool step into the history, so that case is the
# sim test's (PromptUnchangedTests).
# Evidence -> docs/ai/evidence/C03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
MODE=check; BASE="$ROOT/validation/c03-prompt-baseline.json"; DROOT="$ROOT"
PIN="$(cat "$ROOT/scripts/c03-pin")"
# Before anything is installed: the baseline exists, was made at the pinned commit, and that commit is main's ancestor with no C03 code.
[ -f "$BASE" ] || { echo "FAIL no baseline at $BASE: scripts/c03-baseline.sh $PIN prompts makes it"; exit 1; }
BC=$(python3 -I -c "import json,sys; print(json.load(open(sys.argv[1])).get('_commit',''))" "$BASE")
[ "$BC" = "$PIN" ] || { echo "FAIL $BASE was made at '$BC', not at the pinned commit $PIN"; exit 1; }
git merge-base --is-ancestor "$BC" main || { echo "FAIL the baseline's commit $BC is not an ancestor of main"; exit 1; }
git cat-file -e "$BC:Volocal/LLM/ContextBudget.swift" 2>/dev/null && { echo "FAIL the baseline's commit $BC already has the C03 code"; exit 1; }
d() { (cd "$DROOT" && scripts/device.sh "$@"); }   # the baseline builds and drives main's checkout, the check the lane's
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; d cmd "$@" > "$EV/$n.json" 2>&1; }
# state until <expr over ui.brain> holds (the model reloaded at the size asked for).
loaded() {   # <tag> <nCtx or "auto">
  for _ in $(seq 1 90); do c "$1" state '{}'; python3 -I - "$EV/$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
want=r["nCtxAuto"] if sys.argv[2]=="auto" else int(sys.argv[2])
sys.exit(0 if r["nCtx"]==want and r["loadState"]=="ready" else 1)
PY
  done; echo "FAIL the model never loaded at $2"; fail=1
}
# A fixed 80-message conversation: whole exchanges of the same wording on every run.
SEED=$(python3 -I - <<'PY'
import json
m=[]
for i in range(40):
    m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
    m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
)
hashes() {   # <outfile>: sha256 and length of each case's prompt
  python3 -I - "$EV" "$1" <<'PY'
import json,sys,hashlib
ev,out=sys.argv[1:3]
def p(n):
    d=json.load(open(f"{ev}/{n}.json")); r=d.get("result",d); return r.get("lastPrompt") or r["prompt"]
res={}
import re,subprocess,os
def persona(src):
    m=re.search(r'defaultPersonaText = """\n(.*?)\n\s*"""',src,re.S)
    return re.sub(r'\n\s*','',re.sub(r'\\\n\s*','',m.group(1))).strip() if m else None
# The default persona was changed on purpose (platonic, 191900442). The baseline holds the prompts of the pinned commit with its persona, so the
# current default persona text is swapped back for the pinned one: everything else in the prompt is still compared byte for byte.
NEWP=persona(open("Volocal/Persona/PromptComposer.swift").read())
OLDP=persona(subprocess.check_output(["git","show",open("scripts/c03-pin").read().strip()+":Volocal/Persona/PromptComposer.swift"],text=True))
def same_persona(t):
    assert t.count(NEWP)<=1 and (NEWP in t or t.count(OLDP)==1), "the default persona text is not in the prompt once"
    return t.replace(NEWP,OLDP)
for case,f in (("short","short-prompt"),("tools","tool-pass")):
    t=same_persona(p(f)); res[case]={"sha256":hashlib.sha256(t.encode()).hexdigest(),"chars":len(t)}
json.dump(res,open(out,"w"),indent=1,sort_keys=True); print(res)
PY
}

d deploy > "$EV/deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-tok0 llm_config '{}'
ORIGTOK=$(python3 -I -c "import json; d=json.load(open('$EV/00-tok0.json')); print(d.get('result',d)['maxTokens'])" 2>/dev/null)
[ -n "$ORIGTOK" ] || { echo "FAIL could not read the reply setting before changing it"; exit 1; }
# The user's own custom rules would add to every prompt compared with main's: they are set aside for the run (the rule store is emptied)
# and put back, in order and as they were switched, on every exit. Baseline mode drives main's build, which has no rules.
RULESCHANGED=0; PREFILLCHANGED=0
CAMMODE=""; CAMCHANGED=0; TOKCHANGED=1; PREFILL=""
# On every exit path (a failed step, a signal, the end) the settings this run changed go back to what they were.
restore() {
  d cmd idle_hold '{"jobs":[]}' > "$EV/exit-hold.json" 2>&1
  [ "$CAMCHANGED" = 1 ] && [ -n "$CAMMODE" ] && d cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}" > "$EV/exit-camera.json" 2>&1
  if [ "$RULESCHANGED" = 1 ]; then
    d cmd rules_state '{"op":"clear"}' > "$EV/exit-rules-clear.json" 2>&1
    python3 -I - "$EV/00-rules0.json" <<'PY' | while IFS= read -r line; do d cmd rules_state "$line" >> "$EV/exit-rules.json" 2>&1; done
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
for x in r["rules"]: print(json.dumps({"op":"add","id":x["id"],"text":x["text"],"enabled":x["enabled"]}))
PY
  fi
  [ "$PREFILLCHANGED" = 1 ] && [ -n "$PREFILL" ] && d cmd set_setting "{\"key\":\"debug.moodPrefill\",\"value\":$PREFILL}" > "$EV/exit-prefill.json" 2>&1
  [ "$TOKCHANGED" = 1 ] && d cmd llm_config "{\"maxTokens\":$ORIGTOK}" > "$EV/exit-tokens.json" 2>&1
  return 0
}
trap restore EXIT
if [ $MODE = check ]; then
  c 00-rules0 rules_state '{}'
  python3 -I -c "import json; d=json.load(open('$EV/00-rules0.json')); assert d.get('result',d)['count']>=0" 2>/dev/null || { echo "FAIL could not read the custom rules before setting them aside"; exit 1; }
  RULESCHANGED=1
  c 00-rules-off rules_state '{"op":"clear"}'
fi
# The compared prompts are the plain ones, with no `[mood:` prefill opened in the assistant turn (main's baseline was taken that way):
# the setting is read, switched off for the run and put back on every exit, so the comparison never depends on what an earlier check left.
c 00-st state '{}'
PREFILL=$(python3 -I -c "import json; d=json.load(open('$EV/00-st.json')); print(str(d.get('result',d)['settings']['debug']['moodPrefill']).lower())" 2>/dev/null)
[ -n "$PREFILL" ] || { echo "FAIL could not read debug.moodPrefill before changing it"; exit 1; }
PREFILLCHANGED=1
c 00-prefill-off set_setting '{"key":"debug.moodPrefill","value":false}'
c 00-llm llm_config '{"maxTokens":48}'
c 00-open open_settings '{"tab":"brain"}'
ARITH='r["H"]==max(0,r["n"]-r["sys"]-r["rul"]-r["tools"]-r["mem"]-r["rec"]-r["R"]-r["T"]) and r["free"]==r["H"]-r["h"]'

# 0. A prompt the window does not cut, at the automatic size: two exchanges seeded, one fixed question.
SEED2=$(python3 -I - <<'PY'
import json
m=[]
for i in range(2):
    m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
    m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
)
# No note exists for this step: the saved turns are erased and the note job held, so the memory block is empty until memory exists.
c 00-hold idle_hold '{"jobs":["notes"]}'
c 00-erase timeline_erase '{}'
c 00-cam0 state '{}'
CAMMODE=$(python3 -I -c "import json; d=json.load(open('$EV/00-cam0.json')); print(d.get('result',d)['settings']['camera']['mode'])")
[ -n "$CAMMODE" ] || { echo "FAIL could not read camera.mode before changing it"; exit 1; }
CAMCHANGED=1
c 00-camoff set_setting '{"key":"camera.mode","value":"off"}'
c short-seed seed_history "$SEED2"
c short-turn timeline_turn '{"text":"Say hello to me.","until":"firstToken"}' 90
c short-prompt last_prompt '{}'
c short-stop reset_chat '{}'
c tool-pass tool_pass '{"text":"What do you see right now?","tools":["look"],"maxTokens":1,"greedy":true}' 90
c 00-camback set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"; CAMCHANGED=0
HASHFILE="$EV/prompts-$MODE.json"
hashes "$HASHFILE" || { echo "FAIL could not read the prompts"; exit 1; }

# 1. The window fills and the fitter cuts: a small user-override size and a long reply setting leave the fitter less than the window holds.
c 01-set ui_set_text '{"id":"brain.nctx.value","text":"1024"}'
c 01-apply ui_action '{"id":"brain.nctx.apply"}' 200
loaded 01-wait 1024
# 31 = 250 less the 108 tokens `knowledge_search`'s definition and the 111 tokens `calculate`'s definition add to the tool section (the tool terms of `budget_state` with the camera off, 531 before and 642 now, counted with the model's tokenizer), so the turns keep the room they had.
c 01-llm llm_config '{"maxTokens":31}'
# The turn whose prompt is checked is ONE pass: the camera is off, so `look` is not on offer, and the tool section (the memory tool, `knowledge_search` and `calculate`) is the only one in the prompt.
c 01-camoff set_setting '{"key":"camera.mode","value":"off"}'; CAMCHANGED=1
c ov-seed seed_history "$SEED"
c ov-turn timeline_turn '{"text":"Say hello to me.","until":"firstToken"}' 90
c ov-prompt last_prompt '{}'
c ov-state state '{}'
# The window kept `historyKept` messages; the prompt holds the ones the fitter left: its role markers less the system block and the open reply.
[ $MODE = check ] && c ov-budget budget_state '{}'
python3 -I - "$EV" "$MODE" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
kept=r("ov-state")["llm"]["prefix"]["historyKept"]
prompt=r("ov-prompt")["lastPrompt"]
inprompt=prompt.count("<|im_start|>")-2
# One pass, nothing a reply could have left in it: only the memory tool, `knowledge_search` and `calculate` on offer, no call, no result, and the fixed question is the last message.
last=prompt[prompt.rfind("<|im_start|>user"):]
# The tool section offers search_memory, knowledge_search and calculate and nothing else, and the pass holds no call and no result of its own: nothing after the last user message but the opened reply.
import re
names=re.findall(r'"function": \{"name": "([^"]+)"',prompt)
single=names==["search_memory","knowledge_search","calculate"] and "<tool_call>" not in last and "<tool_response>" not in prompt and last.startswith("<|im_start|>user\nSay hello to me.<|im_end|>")
print(("PASS " if single else "FAIL ")+f"the compared prompt is the single pass sent for the fixed question (tools on offer: {names})")
# Part 2: the window is the room, so the fitter drops nothing the window kept, and no turn is over n less the reply reserve.
b=r("ov-budget"); total=r("ov-state")["llm"]["prefix"]["lastTotal"]
ok=single and inprompt==kept and total<=b["n"]-b["R"]
print(("PASS " if ok else "FAIL ")+f"the prompt holds exactly what the window kept ({inprompt} of {kept}) and {total} <= n {b['n']} - R {b['R']}")
sys.exit(0 if ok else 1)
PY
c ov-stop reset_chat '{}'
c 01-camback set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"; CAMCHANGED=0
if [ $MODE = check ]; then
  c 01-budget budget_state '{}'
  ck "$EV/01-budget.json" 'r["n"]==1024 and r["localN"]==1024' "the budget's window is the override size"
  ck "$EV/01-budget.json" "$ARITH" "H equals the arithmetic at the override size"
fi
c 01-llm2 llm_config '{"maxTokens":48}'
python3 -I - "$BASE" "$HASHFILE" "$EV/short-prompt.json" <<'PY' || fail=1
import json,sys,hashlib
b=json.load(open(sys.argv[1])); n=json.load(open(sys.argv[2])); ok=True
d=json.load(open(sys.argv[3])); short=(d.get("result",d)).get("lastPrompt") or d["result"]["prompt"]
import re,subprocess
def persona(src):
    m=re.search(r'defaultPersonaText = """\n(.*?)\n\s*"""',src,re.S)
    return re.sub(r'\n\s*','',re.sub(r'\\\n\s*','',m.group(1))).strip() if m else None
# The default persona was changed on purpose (platonic, 191900442): the pinned commit's persona text goes back in; the rest is compared as it is.
NEWP=persona(open("Volocal/Persona/PromptComposer.swift").read())
OLDP=persona(subprocess.check_output(["git","show",open("scripts/c03-pin").read().strip()+":Volocal/Persona/PromptComposer.swift"],text=True))
assert short.count(NEWP)<=1 and (NEWP in short or short.count(OLDP)==1), "the default persona text is not in the short prompt once"
short=short.replace(NEWP,OLDP)
# The tool section (the memory tool, T04, `knowledge_search`, K05, and `calculate`, always on offer): from the system block's start through `</IMPORTANT>` and the blank line after it.
head="<|im_start|>system\n"; end="</IMPORTANT>\n\n"
assert short.startswith(head+"# Tools"), "the short prompt does not start with the tool section"
cut=short.index(end)+len(end)
section=short[len(head):cut-2]   # through </IMPORTANT>, without the blank line after it
golden=open("VolocalTests/Resources/calculate-tool-section.txt").read()
print(("PASS " if section==golden else "FAIL ")+"the tool section on the phone is the pinned one (VolocalTests/Resources/calculate-tool-section.txt)")
ok&=section==golden
bare=head+short[cut:]
# With any tool on offer the mood instruction carries the existing tool lead (PromptComposer.suffix): put the instruction's own wording back, once.
lead=open("VolocalTests/Resources/memory-tool-lead.txt").read()
assert bare.count(lead)==1, f"the tool lead occurs {bare.count(lead)} times in the short prompt, not once"
bare=bare.replace(lead,"Begin every reply with")
n["short"]={"sha256":hashlib.sha256(bare.encode()).hexdigest(),"chars":len(bare)}
for k in sorted(k for k in b if not k.startswith("_")):
    same=b[k]==n.get(k); ok&=same
    print(("PASS " if same else "FAIL ")+f"prompt {k}: {n.get(k,{}).get('chars')} chars, sha256 {'equals main' if same else 'DIFFERS from main (main: '+str(b[k]['chars'])+' chars)'}"+(" (the tool section cut out)" if k=="short" else ""))
sys.exit(0 if ok and {k for k in b if not k.startswith("_")}==set(n) else 1)
PY

# 2. Back to the automatic size.
c 02-reset ui_action '{"id":"brain.nctx.reset"}' 200
loaded 02-wait auto

# 3. The budget at the automatic size after real turns, meta.tokens and the line.
c 03-reset reset_chat '{}'
for t in "Say hello in one short sentence." "What is a good name for a pet goldfish?" "Name two colors that go well with green."; do c 03-turn timeline_turn "{\"text\":\"$t\"}" 90; done
c 03-budget budget_state '{"rows":12}'
ck "$EV/03-budget.json" 'r["path"]=="local" and r["measured"] and r["windowSource"]=="local" and r["n"]==r["localN"]' "the window is the loaded context"
ck "$EV/03-budget.json" "$ARITH" "H equals n - sys - rul - tools - mem - rec - R - T, free equals H - h"
ck "$EV/03-budget.json" 'r["R"]==r["reserve"]["maxTokens"]+(r["reserve"]["thinkBudget"] if r["reserve"]["thinking"]=="on" else 0)' "R is the user's reply setting (and thinking allowance when on)"
ck "$EV/03-budget.json" 'r["sys"]>0 and r["T"]>0 and r["h"]>0 and r["mem"]==0 and r["rec"]==0' "sys, T and the history are measured; memory and recall are zero until they exist"
ck "$EV/03-budget.json" 'r["rul"]==0' "rul is 0 with the rules off"
# Plan 4.1 (line "Each message's token count is cached (`meta.tokens`...)") and C03 part 1 ("each message's token count is recorded in
# `meta.tokens`"): the message rows, user and assistant, carry it; a `reset` marker has no text and no count.
ck "$EV/03-budget.json" 'len([x for x in r["rows"] if x["role"]!="reset"])>=6 and all(x["tokens"] is not None and x["tokens"]>0 and x["tokenizer"]==r["tokenizer"] for x in r["rows"] if x["role"]!="reset")' "every saved message row (user and assistant, a cut reply included) carries meta.tokens counted by the loaded tokenizer"
ck "$EV/03-budget.json" 'r["lastTurn"]["tokenized"]==0 and r["lastTurn"]["cached"]>=5 and r["history"]["counted"]==r["history"]["messages"]' "the last turn tokenised no message text: every message carried its count"
c 03-open open_settings '{"tab":"brain"}'
for _ in $(seq 1 30); do c 03-state state '{}'; python3 -I - "$EV/03-state.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if r["ui"]["brain"]["budgetLine"].startswith("Budget: n ") else 1)
PY
done
ck "$EV/03-state.json" 'all(t in r["ui"]["brain"]["budgetLine"] for t in ("sys ","rules ","tools ","mem ","rec ","R ","T ","H ","h ","free "))' "the Brain tab's budget line shows every term and h of H"

# 3b. With one rule on, rul is what that rule adds to the system block, measured with the loaded tokenizer (the composed prompt's tokens
# with the rule less without it).
c 03b-t0 compose_prompt '{}'
c 03b-add rules_state '{"op":"add","text":"Keep every reply under twenty words."}'
c 03b-t1 compose_prompt '{}'
c 03b-budget budget_state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
t0,t1,b=r("03b-t0")["tokens"],r("03b-t1")["tokens"],r("03b-budget")
ok=b["rul"]>0 and b["rul"]==t1-t0 and b["rulesUsed"]==1
print(("PASS " if ok else "FAIL ")+f"with one rule on, rul {b['rul']} equals the measured tokens it adds ({t1} - {t0})"); sys.exit(0 if ok else 1)
PY
c 03b-off rules_state '{"op":"clear"}'

# 4. The remote window: the user's value, then the local n (no server is asked: the address is closed).
c 04-url set_setting '{"key":"llm.remote.baseURL","value":"http://127.0.0.1:9/v1"}'
c 04-win set_setting '{"key":"llm.remote.contextWindow","value":12000}'
c 04-mode set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}'
c 04-user budget_state '{"refresh":true}'
ck "$EV/04-user.json" 'r["path"]=="remote" and r["n"]==12000 and r["windowSource"]=="user"' "with the server silent the user's window is used"
c 04-win0 set_setting '{"key":"llm.remote.contextWindow","value":0}'
c 04-auto budget_state '{"refresh":true}'
ck "$EV/04-auto.json" 'r["path"]=="remote" and r["windowSource"]=="local" and r["n"]==r["localN"]' "with neither, the local model's n is the window"
c 04-back set_llm_mode '{"mode":"localOnly"}'
c 04-url0 set_setting '{"key":"llm.remote.baseURL","value":"http://100.119.72.125:8080/v1"}'
echo "C03-budget $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
