#!/usr/bin/env bash
# covers: Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/RemoteHistoryCut.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LLMBackend.swift Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/RemoteUsage.swift
# covers: Volocal/Pipeline/VoicePipeline.swift Volocal/Models/ConversationModel.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsBudget.swift Volocal/Debug/HarnessCommandsTimeline.swift scripts/mac-llm-server.sh
# serial-audio
# C03 part 2 on-device check (remote path, the Mac server with its reported window): with the history under the window the request keeps
# every earlier message byte for byte from turn to turn; with more history than the window the request is cut to it (the server's own
# prompt token count is inside the window less the reply reserve, the cut falls on a whole exchange, and one more exchange would not fit);
# with the server's report gone and no value of the user's, the local n is the window.
# Evidence -> docs/ai/evidence/C03/ (files named r2-*).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C03"; mkdir -p "$EV"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="r2-$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print($2)" "$EV/r2-$1.json"; }
seed() {   # <tag> <exchanges>
  local body; body=$(python3 -I - "$2" <<'PY'
import json,sys
n=int(sys.argv[1]); m=[]
for i in range(n):
    m.append({"role":"user","text":f"Question {i}: tell me one small fact about the number {i*7+3}, in plain words, please."})
    m.append({"role":"assistant","text":f"[mood:happy:2] Fact {i}: the number {i*7+3} is a number you can count to, and that is all I will say about it."})
print(json.dumps({"messages":m}))
PY
)
  c "$1" seed_history "$body" 120
}
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/r2-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-isolate mic_isolate '{"on":true}'
c 00-settings get_settings '{}'
MODE=$(val 00-settings "r['llm']['mode']")
REMOTE=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]["llm"]["remote"]; print(json.dumps({"baseURL": r["baseURL"], "modelName": r["modelName"]}))' "$EV/r2-00-settings.json")
CTXWIN=$(val 00-settings "r['llm']['remote'].get('contextWindow',0)")
c 00-tok llm_config '{}'; ORIGTOK=$(val 00-tok "r['maxTokens']")
ORIGRECALL=$(val 00-settings "str(r.get('memory',{}).get('autoRecall',True)).lower()" 2>/dev/null || echo true)
restore() {
  c 99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":${ORIGRECALL:-true}}"
  c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c 99-remote set_remote "$REMOTE"
  c 99-win set_setting "{\"key\":\"llm.remote.contextWindow\",\"value\":$CTXWIN}"
  c 99-llm llm_config "{\"maxTokens\":$ORIGTOK}"
  c 99-isolate mic_isolate '{"on":false}'
}
trap restore EXIT
c 00-llm llm_config '{"maxTokens":48,"greedy":true}'
c 00-erase timeline_erase '{}'
c 00-recall set_setting '{"key":"memory.autoRecall","value":false}'   # no recall block: the cut is of the conversation itself
c 00-win set_setting '{"key":"llm.remote.contextWindow","value":0}'
c 00-remote set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}"
c 00-mode set_llm_mode '{"mode":"remoteOnly"}'
c 00-reset reset_chat '{}'
c 01-budget budget_state '{"refresh":true}'
ck "$EV/r2-01-budget.json" 'r["path"]=="remote" and r["windowSource"]=="server" and r["n"]>0' "the window is the one the server reports"

# 1. Under the window: the next request keeps every earlier message byte for byte.
seed 02-seed 6
c 02-t0 timeline_turn '{"text":"Name a colour."}' 90
c 02-b0 last_remote_body '{}'
c 02-t1 timeline_turn '{"text":"Name another colour."}' 90
c 02-b1 last_remote_body '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def body(n):
    d=json.load(open(f"{ev}/r2-{n}.json")); return json.loads(d.get("result",d)["body"])["messages"]
a,b=body("02-b0"),body("02-b1")
ok=len(b)>len(a) and b[:len(a)]==a
print(("PASS " if ok else "FAIL ")+f"under the window, request 2's first {len(a)} messages are request 1's, byte for byte ({len(b)} messages)")
sys.exit(0 if ok else 1)
PY

# 2. Over the window: the request is cut to it.
c 03-reset reset_chat '{}'
seed 03-probe 20
c 03-pb budget_state '{}'
NEED=$(python3 -I - "$EV" <<'PY'
import json,sys,math
d=json.load(open(sys.argv[1]+"/r2-03-pb.json")); b=d.get("result",d)
per=b["history"]["tokens"]/max(1,b["history"]["messages"])
print(math.ceil(1.5*b["H"]/(2*per)))
PY
)
c 03-reset2 reset_chat '{}'
seed 03-seed "$NEED"
c 03-t0 timeline_turn '{"text":"Name a colour."}' 120
c 03-b0 last_remote_body '{}'
c 03-s0 state '{}'
c 03-budget budget_state '{}'
# What the notes covered when that request was cut, and the live conversation's sequence numbers (plan 4.4: every exchange a note covers leaves at once).
c 03-mem memory_state '{}'
c 03-win timeline_window '{}'
c 03-t1 timeline_turn '{"text":"Name another colour."}' 120
c 03-b1 last_remote_body '{}'
python3 -I - "$EV" "$NEED" "$BASE" <<'PY' || fail=1
import json,sys,urllib.request
ev,need,base=sys.argv[1],int(sys.argv[2]),sys.argv[3]
def r(n): d=json.load(open(f"{ev}/r2-{n}.json")); return d.get("result",d)
def body(n): return json.loads(r(n)["body"])["messages"]
b0,b1,bud=body("03-b0"),body("03-b1"),r("03-budget")
def post(path,obj):
    q=urllib.request.Request(base+path,data=json.dumps(obj).encode(),headers={"Content-Type":"application/json"})
    return json.load(urllib.request.urlopen(q,timeout=60))
# The server's own count of the request it was sent, made independently of the usage it reported: its template applied to the messages, then
# its tokenizer over the result.
sent=json.loads(r("03-b0")["body"]); tpl={"messages":sent["messages"]}
for k in ("tools","chat_template_kwargs"):
    if k in sent: tpl[k]=sent[k]
per=2*bud["history"]["tokens"]/max(1,bud["history"]["messages"])   # tokens of one exchange, measured
counted=len(post("/tokenize",{"content":post("/apply-template",tpl)["prompt"],"parse_special":True})["tokens"]); n=bud["n"]; R=bud["R"]
reported=r("03-s0")["llm"]["remote"]["usagePromptTokens"]
used=counted
ok=[]
def chk(name,cond,detail): ok.append(cond); print(("PASS " if cond else "FAIL ")+name+" "+detail)
chk("the request was cut: it carries fewer messages than the conversation",len(b0)<2*need+2,f"{len(b0)} of {2*need+2}")
chk("the server's own token count of the request is inside the window less the reply reserve",used<=n-R,f"{used} of n {n} - R {R}")
chk("the server reported its usage and it equals its own tokenizer's count of the same request",isinstance(reported,int) and reported==counted,f"reported {reported}, counted {counted}")
chk("the cut falls on a whole exchange",b0[0]["role"]=="system" and b0[1]["role"]=="user",f"{b0[0]['role']},{b0[1]['role']}")
# Plan 4.4: every exchange a note covers leaves at once, so the cut keeps as much as fits except the exchanges a note covers. The exchange just before the
# first one kept is covered when the notes reach its last message (`coveredThrough` of the memory state when the request was cut).
first=b0[1]["content"]; seq_first=next((m["seq"] for m in r("03-win")["messages"] if m["role"]=="user" and m["text"]==first),None)
through=r("03-mem")["coveredThrough"]; covered=seq_first is not None and through>=seq_first-1
chk("the cut keeps as much as fits, except the exchanges a note covers: one more exchange would not fit or a note covers it",covered or used+per>n-R,f"{used} + one exchange {per:.0f} vs {n-R}; first kept message seq {seq_first}, notes cover through {through}")
# The next request: the cut moved forward by whole exchanges only (what is kept is the newest).
k0=len([m for m in b0 if m["role"]=="user"]); k1=len([m for m in b1 if m["role"]=="user"])
chk("the next request keeps the newest turns and is still cut to the window",b1[-1]["role"]=="user" and k1<=k0+1,f"user turns {k0} then {k1}")
sys.exit(0 if all(ok) else 1)
PY

# 3. With the server's report gone and no value of the user's, the local n is the window.
c 04-remote set_remote '{"baseURL":"http://127.0.0.1:9/v1","modelName":"local"}'
c 04-mode set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}'
c 04-budget budget_state '{"refresh":true}'
ck "$EV/r2-04-budget.json" 'r["path"]=="remote" and r["windowSource"]=="local" and r["n"]==r["localN"]' "with no report and no value the local n is the window"
echo "C03-remote $([ $fail = 0 ] && echo PASS || echo FAIL)"; exit $fail
