#!/usr/bin/env bash
# covers: Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/ChatTemplates.swift Volocal/Memory Volocal/Models/ConversationModel.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Settings/BrainSettingsModel.swift Volocal/Settings/BrainSettingsView.swift Volocal/Debug/HarnessCommandsBudget.swift
# serial-audio
# C03 part 1 on-device check (the budget): `budget_state` equals the arithmetic H = n - sys - rul - tools - mem - rec - R - T at the
# automatic size and at one override size; every turn's rows carry meta.tokens and a turn tokenises no text the window already
# holds; the Brain tab's budget line shows the terms; the remote window follows the user's value and then the local n; a normal
# turn's first token and first audio are not worse than the baseline recorded on main's build.
#   validation/c03-budget.sh baseline   run on main's build BEFORE the C03 code is installed: writes docs/ai/evidence/C03/baseline.json
#   validation/c03-budget.sh            the check (needs that baseline)
# Evidence -> docs/ai/evidence/C03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
D=scripts/device.sh
MODE="${1:-check}"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# The injected turns: a short, fixed set, each timed from the utterance to the first token and to the first audio.
PROMPTS=("Say hello in one short sentence." "What is a good name for a pet goldfish?" "Name two colors that go well with green.")
turns() {   # <tag>
  c "$1-reset" reset_chat '{}'
  local i=0
  for p in "${PROMPTS[@]}"; do
    i=$((i+1))
    c "$1-audio$i" tts_capture "{\"llm\":\"$p\"}" 150
  done
}
medians() {   # <tag> -> JSON of the three runs' first audio
  python3 -I - "$EV" "$1" <<'PY'
import json,sys
ev,tag=sys.argv[1:3]
a=[]
for i in (1,2,3):
    d=json.load(open(f"{ev}/{tag}-audio{i}.json")); a.append(d.get("result",d)["firstAudioMs"])
print(json.dumps({"firstAudioMs":a}))
PY
}

$D deploy > "$EV/deploy-$MODE.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-mode set_llm_mode '{"mode":"localOnly"}'
c 00-erase timeline_erase '{}'
c 00-llm llm_config '{"maxTokens":48}'

if [ "$MODE" = baseline ]; then
  turns base
  for i in 1 2 3; do c "base-tok$i" timeline_turn "{\"text\":\"${PROMPTS[$((i-1))]}\"}" 90; done
  python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
out={"firstAudioMs":[r(f"base-audio{i}")["firstAudioMs"] for i in (1,2,3)],"firstTokenMs":[r(f"base-tok{i}")["firstTokenMs"] for i in (1,2,3)]}
json.dump(out,open(f"{ev}/baseline.json","w"),indent=1); print("baseline recorded",out)
PY
  exit 0
fi
[ -f "$EV/baseline.json" ] || { echo "FAIL no baseline: run 'validation/c03-budget.sh baseline' on main's build first"; exit 1; }

ARITH='r["H"]==max(0,r["n"]-r["sys"]-r["rul"]-r["tools"]-r["mem"]-r["rec"]-r["R"]-r["T"]) and r["free"]==r["H"]-r["h"]'

# 1. The automatic size: three turns, then the budget.
turns t
for i in 1 2 3; do c "t-tok$i" timeline_turn "{\"text\":\"${PROMPTS[$((i-1))]}\"}" 90; done
c 01-budget budget_state '{"rows":12}'
ck "$EV/01-budget.json" 'r["path"]=="local" and r["measured"] and r["windowSource"]=="local" and r["n"]==r["localN"]' "the window is the loaded context"
ck "$EV/01-budget.json" "$ARITH" "H equals n - sys - rul - tools - mem - rec - R - T, free equals H - h"
ck "$EV/01-budget.json" 'r["R"]==r["reserve"]["maxTokens"]+(r["reserve"]["thinkBudget"] if r["reserve"]["thinking"]=="on" else 0)' "R is the user's reply setting (and thinking allowance when on)"
ck "$EV/01-budget.json" 'r["sys"]>0 and r["T"]>0 and r["h"]>0 and r["rul"]==0 and r["mem"]==0 and r["rec"]==0' "sys, T and the history are measured; rules, memory and recall are zero until they exist"
ck "$EV/01-budget.json" 'len(r["rows"])>=6 and all(x["tokens"] is not None and x["tokens"]>0 and x["tokenizer"]==r["tokenizer"] for x in r["rows"])' "every saved row carries meta.tokens counted by the loaded tokenizer"
ck "$EV/01-budget.json" 'r["lastTurn"]["tokenized"]==0 and r["lastTurn"]["cached"]>=5 and r["history"]["counted"]==r["history"]["messages"]' "the last turn tokenised no message text: every message carried its count"

# 2. The Brain tab shows the line with the terms.
c 02-open open_settings '{"tab":"brain"}'
for _ in $(seq 1 30); do c 02-state state '{}'; python3 -I - "$EV/02-state.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if r["ui"]["brain"]["budgetLine"].startswith("Budget: n ") else 1)
PY
done
ck "$EV/02-state.json" 'all(t in r["ui"]["brain"]["budgetLine"] for t in ("sys ","rules ","tools ","mem ","rec ","R ","T ","H ","h ","free "))' "the Brain tab's budget line shows every term and h of H"

# 3. One override size: the model reloads at it and the budget follows.
c 03-set ui_set_text '{"id":"brain.nctx.value","text":"4096"}'
c 03-apply ui_action '{"id":"brain.nctx.apply"}' 200
for _ in $(seq 1 90); do c 03-wait state '{}'; python3 -I - "$EV/03-wait.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
sys.exit(0 if r["nCtx"]==4096 and r["loadState"]=="ready" else 1)
PY
done
c 03-turn timeline_turn '{"text":"Say hello in one short sentence."}' 90
c 03-budget budget_state '{}'
ck "$EV/03-budget.json" 'r["n"]==4096 and r["localN"]==4096' "the budget's window is the override size"
ck "$EV/03-budget.json" "$ARITH" "H equals the arithmetic at the override size"
c 03-reset ui_action '{"id":"brain.nctx.reset"}' 200
for _ in $(seq 1 90); do c 03-wait2 state '{}'; python3 -I - "$EV/03-wait2.json" "$EV/01-budget.json" <<'PY' && break
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
n=json.load(open(sys.argv[2])); n=n.get("result",n)["n"]
sys.exit(0 if r["nCtx"]==n and r["loadState"]=="ready" else 1)
PY
done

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

# 5. A normal turn is not slower than main's: the median of three, against the baseline's slowest run.
turns after
for i in 1 2 3; do c "after-tok$i" timeline_turn "{\"text\":\"${PROMPTS[$((i-1))]}\"}" 90; done
python3 -I - "$EV" <<'PY' || fail=1
import json,sys,statistics
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
base=json.load(open(f"{ev}/baseline.json"))
now={"firstAudioMs":[r(f"after-audio{i}")["firstAudioMs"] for i in (1,2,3)],"firstTokenMs":[r(f"after-tok{i}")["firstTokenMs"] for i in (1,2,3)]}
json.dump(now,open(f"{ev}/after.json","w"),indent=1)
ok=True
for k in ("firstTokenMs","firstAudioMs"):
    m=statistics.median(now[k]); lim=max(base[k]); good=m<=lim; ok&=good
    print(("PASS " if good else "FAIL ")+f"{k}: median {m:.0f} ms against the baseline's slowest run {lim:.0f} ms")
sys.exit(0 if ok else 1)
PY
echo "C03-budget $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
