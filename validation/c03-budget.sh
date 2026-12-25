#!/usr/bin/env bash
# covers: Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/RemoteUsage.swift Volocal/LLM/PromptAssembly.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/ChatTemplates.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/BrainSettingsModel.swift Volocal/Settings/BrainSettingsView.swift Volocal/Debug/HarnessCommandsBudget.swift
# serial-audio
# C03 part 1 on-device check. The prompts the model reads are unchanged: a seeded conversation that fills the window at a small user
# override size and at the automatic size, and a tool-bearing prompt, each rendered prompt's sha256 and length equal the baseline
# produced by the same steps on main's build. Also: `budget_state` equals the arithmetic H = n - sys - rul - tools - mem - rec - R - T
# at both sizes; every turn's rows carry meta.tokens and a turn tokenises no text the window already holds; the Brain tab's line shows
# the terms; the remote window follows the user's value and then the local n.
#   validation/c03-budget.sh baseline <file>   on main's build (4dfb9eef), before the C03 code is installed: writes the prompt hashes to <file>
#   validation/c03-budget.sh [<file>]          the check; <file> defaults to
# What main exposes for this: `seed_history` (user and assistant messages, no tool steps), `timeline_turn`, `last_prompt` and `tool_pass`
# (a tool-bearing prompt). It has no command that seeds a tool step into the history, so that case is the sim test's
# (PromptUnchangedTests); nothing is added to main's build for the baseline.
# Evidence -> docs/ai/evidence/C03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
D=scripts/device.sh
MODE=check; BASE="$ROOT/validation/c03-prompt-baseline.json"
if [ "${1:-}" = baseline ]; then MODE=baseline; BASE="${2:?baseline needs the file to write}"; elif [ -n "${1:-}" ]; then BASE="$1"; fi
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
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
# A fixed 30-message conversation: whole exchanges of the same wording on every run.
SEED=$(python3 -I - <<'PY'
import json
m=[]
for i in range(15):
    m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
    m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
)
# prompt <case> <outfile json>: seeds the conversation, starts one turn and reads the prompt it was rendered from.
prompt_of_turn() {
  c "$1-seed" seed_history "$SEED"
  c "$1-turn" timeline_turn '{"text":"What was the very first question I asked?","until":"firstToken"}' 90
  c "$1-prompt" last_prompt '{}'
  c "$1-stop" reset_chat '{}'
}
hashes() {   # <outfile>: sha256 and length of each case's prompt
  python3 -I - "$EV" "$1" <<'PY'
import json,sys,hashlib
ev,out=sys.argv[1:3]
def p(n):
    d=json.load(open(f"{ev}/{n}.json")); r=d.get("result",d); return r.get("lastPrompt") or r["prompt"]
res={}
for case,f in (("full-override","ov-prompt"),("full-auto","auto-prompt"),("tools","tool-pass")):
    t=p(f); res[case]={"sha256":hashlib.sha256(t.encode()).hexdigest(),"chars":len(t)}
json.dump(res,open(out,"w"),indent=1,sort_keys=True); print(res)
PY
}

$D deploy > "$EV/deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-llm llm_config '{"maxTokens":48}'
c 00-open open_settings '{"tab":"brain"}'
ARITH='r["H"]==max(0,r["n"]-r["sys"]-r["rul"]-r["tools"]-r["mem"]-r["rec"]-r["R"]-r["T"]) and r["free"]==r["H"]-r["h"]'

# 1. The window fills at a small user-override size: the prompt of one turn.
c 01-set ui_set_text '{"id":"brain.nctx.value","text":"2048"}'
c 01-apply ui_action '{"id":"brain.nctx.apply"}' 200
loaded 01-wait 2048
c ov-seed seed_history "$SEED"
c ov-turn timeline_turn '{"text":"What was the very first question I asked?","until":"firstToken"}' 90
c ov-prompt last_prompt '{}'
if [ $MODE = check ]; then
  c 01-budget budget_state '{}'
  ck "$EV/01-budget.json" 'r["n"]==2048 and r["localN"]==2048' "the budget's window is the override size"
  ck "$EV/01-budget.json" "$ARITH" "H equals the arithmetic at the override size"
fi
c ov-stop reset_chat '{}'

# 2. The automatic size: the same conversation, then a tool-bearing prompt.
c 02-reset ui_action '{"id":"brain.nctx.reset"}' 200
loaded 02-wait auto
prompt_of_turn auto
c tool-pass tool_pass '{"text":"What do you see right now?","tools":["look"],"maxTokens":1,"greedy":true}' 90
HASHFILE="$EV/prompts-$MODE.json"; [ $MODE = baseline ] && HASHFILE="$BASE"
hashes "$HASHFILE" || { echo "FAIL could not read the prompts"; exit 1; }
if [ $MODE = baseline ]; then echo "baseline written to $BASE"; exit 0; fi
[ -f "$BASE" ] || { echo "FAIL no baseline at $BASE: run 'validation/c03-budget.sh baseline <file>' on main's build"; exit 1; }
python3 -I - "$BASE" "$HASHFILE" <<'PY' || fail=1
import json,sys
b=json.load(open(sys.argv[1])); n=json.load(open(sys.argv[2])); ok=True
for k in sorted(b):
    same=b[k]==n.get(k); ok&=same
    print(("PASS " if same else "FAIL ")+f"prompt {k}: {n.get(k,{}).get('chars')} chars, sha256 {'equals main' if same else 'DIFFERS from main (main: '+str(b[k]['chars'])+' chars)'}")
sys.exit(0 if ok and set(b)==set(n) else 1)
PY

# 3. The budget at the automatic size after real turns, meta.tokens and the line.
c 03-reset reset_chat '{}'
for t in "Say hello in one short sentence." "What is a good name for a pet goldfish?" "Name two colors that go well with green."; do c 03-turn timeline_turn "{\"text\":\"$t\"}" 90; done
c 03-budget budget_state '{"rows":12}'
ck "$EV/03-budget.json" 'r["path"]=="local" and r["measured"] and r["windowSource"]=="local" and r["n"]==r["localN"]' "the window is the loaded context"
ck "$EV/03-budget.json" "$ARITH" "H equals n - sys - rul - tools - mem - rec - R - T, free equals H - h"
ck "$EV/03-budget.json" 'r["R"]==r["reserve"]["maxTokens"]+(r["reserve"]["thinkBudget"] if r["reserve"]["thinking"]=="on" else 0)' "R is the user's reply setting (and thinking allowance when on)"
ck "$EV/03-budget.json" 'r["sys"]>0 and r["T"]>0 and r["h"]>0 and r["rul"]==0 and r["mem"]==0 and r["rec"]==0' "sys, T and the history are measured; rules, memory and recall are zero until they exist"
ck "$EV/03-budget.json" 'len(r["rows"])>=6 and all(x["tokens"] is not None and x["tokens"]>0 and x["tokenizer"]==r["tokenizer"] for x in r["rows"])' "every saved row carries meta.tokens counted by the loaded tokenizer"
ck "$EV/03-budget.json" 'r["lastTurn"]["tokenized"]==0 and r["lastTurn"]["cached"]>=5 and r["history"]["counted"]==r["history"]["messages"]' "the last turn tokenised no message text: every message carried its count"
c 03-open open_settings '{"tab":"brain"}'
for _ in $(seq 1 30); do c 03-state state '{}'; python3 -I - "$EV/03-state.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if r["ui"]["brain"]["budgetLine"].startswith("Budget: n ") else 1)
PY
done
ck "$EV/03-state.json" 'all(t in r["ui"]["brain"]["budgetLine"] for t in ("sys ","rules ","tools ","mem ","rec ","R ","T ","H ","h ","free "))' "the Brain tab's budget line shows every term and h of H"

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
