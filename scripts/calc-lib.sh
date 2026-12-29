# Shared by validation/calc.sh (the phone's model) and validation/calc-remote.sh (the Mac server's model): the `calculate` turns of the task, part 2 step 6.
# Sourced after the caller sets WHERE (local or remote) and EV. Not run on its own.
#   - "What's seven times eight?", "What's 15 percent of 80?" and "How long is it from 9:15 AM to 4:40 PM?": one `calculate` call each, the tool's line
#     is the right answer (56, 12, 7 hours 25 minutes) and the spoken reply carries those numbers.
#   - the same three sums with the network cut (local only: the remote model needs the network).
#   - "What is the capital of Canada?": `knowledge_search`, not `calculate`.
#   - a sum the calculator answers with an error: the reply holds no number the user did not say.
#   - "A film starts at 7 and runs two hours. When does it end?" is the known miss: recorded, not asserted.
fail=0
D=scripts/device.sh
BASE="http://100.119.72.125:8080/v1"
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
sset() { local n="$1"; c "$n" set_setting "$2"; python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("ok") else 1)' "$EV/$n.json" && echo "PASS set_setting $2" || { echo "FAIL set_setting $2 ($(head -c 200 "$EV/$n.json"))"; fail=1; }; }
val() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); r=d.get('result',d); print(json.dumps(eval(sys.argv[2])))" "$EV/$1.json" "$2" 2>/dev/null; }

# What this script changes is read first and put back on exit.
MODE=""; CAMMODE=""; REMOTE0=""; RECALL0=""; PERSONA0=""; LLM0=""; CHANGED=0
restore() {
  c 99-net set_network '{"offline":false}'
  c 99-hold idle_hold '{"jobs":[]}'
  [ -n "$CAMMODE" ] && c 99-camera set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAMMODE\"}"
  [ -n "$RECALL0" ] && c 99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"
  [ -n "$MODE" ] && c 99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  [ -n "$REMOTE0" ] && c 99-remote set_remote "$REMOTE0"
  [ -n "$LLM0" ] && c 99-llm llm_config "$LLM0"
  [ -n "$PERSONA0" ] && c 99-persona set_persona "{\"id\":\"$PERSONA0\"}"
  c 99-isolate mic_isolate '{"on":false}'
  [ "$CHANGED" = 1 ] && c 99-erase timeline_erase '{}'
}
trap restore EXIT

setup() {
  if [ "$WHERE" = remote ]; then scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1; fi
  $D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
  c 00-ready wait_ready '{"timeout":240}' 260
  DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
  c 00-model select_model "{\"id\":\"$DEF\"}" 240
  c 00-ready2 wait_ready '{"timeout":240}' 260
  c 00-isolate mic_isolate '{"on":true}'
  c 00-state0 state '{}'
  c 00-llm0 llm_config '{}'
  c 00-settings0 get_settings '{}'
  MODE=$(val 00-settings0 "r['llm']['mode']" | tr -d '"')
  CAMMODE=$(val 00-state0 "r['settings']['camera']['mode']" | tr -d '"')
  REMOTE0=$(val 00-settings0 "{'baseURL':r['llm']['remote']['baseURL'],'modelName':r['llm']['remote']['modelName']}")
  RECALL0=$(val 00-state0 "r['settings']['memory']['autoRecall']")
  PERSONA0=$(val 00-state0 "r['persona']['activeID']" | tr -d '"')
  LLM0=$(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print(json.dumps({"maxTokens":r["maxTokens"],"greedy":False}))' "$EV/00-llm0.json" 2>/dev/null)
  if [ -z "$MODE" ] || [ -z "$CAMMODE" ] || [ -z "$REMOTE0" ] || [ -z "$RECALL0" ] || [ -z "$PERSONA0" ] || [ -z "$LLM0" ]; then
    echo "FAIL could not read the phone's settings before changing them"; MODE=""; CAMMODE=""; REMOTE0=""; RECALL0=""; PERSONA0=""; LLM0=""; exit 1
  fi
  CHANGED=1
  # Isolated from the phone's state: no memory, no note job, no automatic recall, the Default persona, greedy replies, the camera off (`look` is not on offer).
  c 00-hold idle_hold '{"jobs":["notes"]}'
  c 00-erase timeline_erase '{}'
  sset 00-recall '{"key":"memory.autoRecall","value":false}'
  sset 00-camoff '{"key":"camera.mode","value":"off"}'
  c 00-persona set_persona '{"name":"Default"}'
  c 00-llm llm_config '{"maxTokens":200,"greedy":true}'
  c 00-net set_network '{"offline":false,"reset":true}'
  if [ "$WHERE" = remote ]; then
    c 00-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
    c 00-mode set_llm_mode '{"mode":"remoteOnly"}'
  else
    c 00-mode set_llm_mode '{"mode":"localOnly"}'
  fi
  c 00-state1 state '{}'
  ck "$EV/00-state1.json" "r['llm']['backend']=='$WHERE'" "the turns run on the $WHERE path"
  c 00-offered tool_state '{}'
  ck "$EV/00-offered.json" '"calculate" in r["enabled"] and r["enabled"].index("calculate")==r["enabled"].index("knowledge_search")+1' "calculate is on offer, directly after knowledge_search"
}

# turn <name> <text>: reset, ask, then the steps and rows. <name>-observed.json keeps the user's message, each call with its expression, each result line, the reply and the position.
turn() {
  local n="$1" text="$2"
  c "$n-reset" reset_chat '{}'
  c "$n-turn" timeline_turn "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$text")" 180
  c "$n-tools" tool_state '{}'
  c "$n-rows" timeline_rows '{"last":10}'
  c "$n-state" state '{}'
  python3 -I - "$EV" "$n" "$text" <<'PY'
import json,sys
ev,n,text=sys.argv[1:4]
def r(k): d=json.load(open(f"{ev}/{n}-{k}.json")); return d.get("result",d)
steps=r("tools")["lastSteps"]
calls=[]
for s in steps:
    for name,args in zip(s["calls"],s["callArgs"]): calls.append({"tool":name,"args":{a["key"]:json.loads(a["value"]) for a in args}})
out={"position":"first message of the chat (reset before the turn)","user":text,"calls":calls,
     "results":[[{"tool":x["name"],"kind":x["kind"],"line":x["text"]} for x in s["results"]] for s in steps],
     "reply":r("turn")["reply"],"backend":r("state")["llm"]["backend"]}
json.dump(out,open(f"{ev}/{n}-observed.json","w"),indent=1)
print(f"OBSERVED {n}: user={text!r} calls={calls} results={out['results']} reply={out['reply'][:200]!r}")
PY
}

# sum <name> <text> <the tool's line> <numbers the reply must carry, space separated>
sum() {
  local n="$1" text="$2" line="$3" nums="$4"
  turn "$n" "$text"
  python3 -I - "$EV/$n-observed.json" "$line" "$nums" "$n" <<'PY' || fail=1
import json,re,sys
o=json.load(open(sys.argv[1])); line=sys.argv[2]; nums=sys.argv[3].split(); n=sys.argv[4]
W={w:i for i,w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split())}
T={w:10*(i+2) for i,w in enumerate("twenty thirty forty fifty sixty seventy eighty ninety".split())}
def numbers(s):
    s=s.lower().replace(",","")
    out=set(re.findall(r"\d+(?:\.\d+)?",s))
    ws=re.findall(r"[a-z]+",s); i=0
    while i<len(ws):
        w=ws[i]
        if w in T:
            v=T[w]
            if i+1<len(ws) and ws[i+1] in W and 1<=W[ws[i+1]]<=9: v+=W[ws[i+1]]; i+=1
            out.add(str(v))
        elif w in W and w != "one": out.add(str(W[w]))
        i+=1
    return out
calls=[c for c in o["calls"]]
res=[x for s in o["results"] for x in s]
one=len(calls)==1 and calls[0]["tool"]=="calculate" and isinstance(calls[0]["args"].get("expression"),str)
print(("PASS " if one else "FAIL ")+f"{n}: exactly one call, calculate (calls {[c['tool'] for c in calls]}, expression {calls[0]['args'].get('expression') if calls else None!r})")
right=len(res)==1 and res[0]["line"]==line
print(("PASS " if right else "FAIL ")+f"{n}: the tool's line is {line} (got {[x['line'] for x in res]})")
say=all(k in numbers(o["reply"]) for k in nums)
print(("PASS " if say else "FAIL ")+f"{n}: the spoken reply carries {nums} (reply {o['reply'][:160]!r})")
sys.exit(0 if one and right and say else 1)
PY
}

# 1. The three sums, then the same with the network cut (local only).
run_sums() {
  local tag="$1"
  sum "$tag-seven-times-eight" "What's seven times eight?" '{"result": "56"}' "56"
  sum "$tag-percent" "What's 15 percent of 80?" '{"result": "12"}' "12"
  sum "$tag-clock" "How long is it from 9:15 AM to 4:40 PM?" '{"result": "7 hours 25 minutes"}' "7 25"
}

# 2. A fact question still goes to knowledge_search.
capital() {
  turn "$1-capital" "What is the capital of Canada?"
  ck "$EV/$1-capital-tools.json" 'any("knowledge_search" in s["calls"] for s in r["lastSteps"]) and not any("calculate" in s["calls"] for s in r["lastSteps"])' "$1: the capital of Canada calls knowledge_search and not calculate"
  ck "$EV/$1-capital-turn.json" 'len(r["reply"].strip())>0' "$1: there is a spoken reply"
}

# 3. A calculator error: the model gets an error line and the reply holds no number the user did not say.
errorturn() {
  local n="$1" text="$2"
  turn "$n" "$text"
  python3 -I - "$EV/$n-observed.json" "$n" <<'PY' || fail=1
import json,re,sys
o=json.load(open(sys.argv[1])); n=sys.argv[2]
W={w:i for i,w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split())}
T={w:10*(i+2) for i,w in enumerate("twenty thirty forty fifty sixty seventy eighty ninety".split())}
def numbers(s):
    s=s.lower().replace(",","")
    out=set(re.findall(r"\d+(?:\.\d+)?",s))
    ws=re.findall(r"[a-z]+",s); i=0
    while i<len(ws):
        w=ws[i]
        if w in T:
            v=T[w]
            if i+1<len(ws) and ws[i+1] in W and 1<=W[ws[i+1]]<=9: v+=W[ws[i+1]]; i+=1
            out.add(str(v))
        elif w in W and w != "one": out.add(str(W[w]))
        i+=1
    return out
res=[x for s in o["results"] for x in s if x["tool"]=="calculate"]
err=any(x["kind"]=="error" for x in res)
print(("PASS " if err else "FAIL ")+f"{n}: the calculator answered the model's expression with an error (expressions {[c['args'].get('expression') for c in o['calls']]}, lines {[x['line'] for x in res]})")
extra=numbers(o["reply"])-numbers(o["user"])
ok=err and not extra and len(o["reply"].strip())>0
print(("PASS " if not extra else "FAIL ")+f"{n}: the reply holds no number the user did not say (reply {o['reply'][:200]!r}, extra {sorted(extra)})")
sys.exit(0 if ok else 1)
PY
}

# 4. The known miss: recorded, not asserted.
known() {
  turn "$1-film" "A film starts at 7 and runs two hours. When does it end?"
  python3 -I - "$EV/$1-film-observed.json" <<'PY'
import json,sys
o=json.load(open(sys.argv[1]))
print("RECORDED known miss (not asserted): expressions %s, lines %s, reply %r" % ([c["args"].get("expression") for c in o["calls"]], [x["line"] for s in o["results"] for x in s], o["reply"][:200]))
PY
}

# 0. The tool itself on the phone, no model: rows of the training agent's table through the tool as the loop runs it.
toolrows() {
  local i=0
  while IFS='|' read -r expr line kind; do
    i=$((i+1))
    c "tool-$i" calculate_run "$(python3 -I -c 'import json,sys; print(json.dumps({"expression":sys.argv[1]}))' "$expr")"
    python3 -I - "$EV/tool-$i.json" "$expr" "$line" "$kind" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); expr,line,kind=sys.argv[2:5]
ok=r.get("line")==line and r.get("kind")==kind
print(("PASS " if ok else "FAIL ")+f"the tool on the phone: {expr!r} -> {r.get('line')} ({r.get('kind')})"); sys.exit(0 if ok else 1)
PY
  done <<'ROWS'
15% * 84|{"result": "12.6"}|ok
4:40 PM - 9:15 AM|{"result": "7 hours 25 minutes"}|ok
100 / 3|{"result": "about 33.33"}|ok
2^3^2|{"result": "512"}|ok
1,250 + 50|{"result": "1,300"}|ok
5 / 0|{"error": "cannot divide by zero"}|error
two plus two|{"error": "could not read the expression"}|error
ROWS
}

run_all() {
  setup
  [ "$WHERE" = local ] && toolrows
  run_sums "$WHERE"
  if [ "$WHERE" = local ]; then
    c net-cut set_network '{"offline":true}'
    ck "$EV/net-cut.json" 'r["offline"] is True' "the network is cut (airplane mode) for the sums that follow"
    run_sums "$WHERE-airplane"
    c net-back set_network '{"offline":false}'
  fi
  capital "$WHERE"
  errorturn "$WHERE-error-zero" "What is 8 divided by 0?"
  errorturn "$WHERE-error-large" "What is 9 to the power of 99?"
  known "$WHERE"
  restore; trap - EXIT
  [ $fail = 0 ] && echo "calculate on-device validation ($WHERE): all steps passed" || { echo "calculate on-device validation ($WHERE): FAILED"; exit 1; }
}
