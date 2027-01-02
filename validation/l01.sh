#!/usr/bin/env bash
# L01 (spec section K, the perception loop): a situation report goes through the normal reply path to the Mac's model and what comes back is handled
# by the loop's rules. Mechanics only, never the model's words: the request carries the perception paragraph and a `Situation:` message; a spoken answer
# is an act `said` with the report in the history before the reply and the phone speaking it, a quiet one leaves no act and no report in the history; an
# addressed utterance settles the pending act `answered`; the answer is two steps: a decision request first (lowest temperature, short max_tokens, the
# tools in the prompt and no call allowed), then the turn's streaming request only when the decision did not say `[quiet]`; a tick with nothing new settles nothing twice.
# covers: Volocal/Perception/PerceptionLoop.swift Volocal/Perception/PerceptionStore.swift Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/Perception/PerceptionDecision.swift Volocal/LLM/NoteWriters.swift Volocal/Debug/HarnessCommandsPerception.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMManager.swift Volocal/Memory/TimelineTypes.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet. Evidence -> docs/ai/evidence/L01/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/L01"; mkdir -p "$EV"; rm -f "$EV"/*.json
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# py <evidence names...> -- <python expression over r1..>, printing PASS/FAIL with the message
ck() { python3 -I - "$EV" "$1" "$2" <<'PY' || fail=1
import json,sys,os
ev,expr,msg=sys.argv[1:4]
def load(n):
    d=json.load(open(os.path.join(ev,n+".json"))); return d.get("result",d)
class R(dict):
    def __missing__(self,k): return load(k)
env=R()
ok=bool(eval(expr,{"r":env,"load":load,"json":json,"os":os}))
print(("PASS " if ok else "FAIL ")+msg); sys.exit(0 if ok else 1)
PY
}
curl -sf -m 5 "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer"; exit 1; }
$D deploy >/dev/null || { echo "FAIL deploy"; exit 1; }
$D cmd wait_ready '{"timeout":300}' 310 > "$EV/wait_ready.json" 2>&1 || { echo "FAIL wait_ready"; exit 1; }
c settings0 get_settings
MODE0="$(python3 -I -c "import json;d=json.load(open('$EV/settings0.json'));print(d.get('result',d)['llm']['mode'])")"
REMOTE0="$(python3 -I -c "import json;d=json.load(open('$EV/settings0.json'));print(json.dumps(d.get('result',d)['llm']['remote']))")"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd set_remote "$REMOTE0" >/dev/null 2>&1; $D cmd set_llm_mode "{\"mode\":\"$MODE0\"}" >/dev/null 2>&1
  $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  $D cmd phone_reset >/dev/null 2>&1
  exit $rc
}
trap restore EXIT
$D cmd mic_isolate '{"on":true}' >/dev/null
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"perception"}' >/dev/null
$D cmd reset_chat >/dev/null
c obs1 perception_observe '{"sense":"location","text":"home since 5:30 pm"}'
c heard1 perception_overheard '{"text":"I will call her after dinner.","speaker":"Lance"}'
c state0 state

echo "== a report goes to the Mac and is handled by the loop"
c tick1 perception_tick '{}' 150
ck 'r["tick1"]["sent"]' "the report was sent"
c llmcfg llm_config '{}'
c dbody1 last_remote_body '{"decision":true}'
# The turn's request exists only when the decision did not say quiet.
if python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));d=d.get('result',d);sys.exit(0 if 'turn' in d.get('requests',[]) else 1)" "$EV/tick1.json"; then
  c body1 last_remote_body '{}'; TURN=1
else cp "$EV/dbody1.json" "$EV/body1.json"; TURN=0; fi
python3 -I - "$EV" "$BASE" "$TURN" <<'PY' || fail=1
import json,sys,os,urllib.request
ev,base,turn=sys.argv[1],sys.argv[2],sys.argv[3]=="1"
def load(n):
    d=json.load(open(os.path.join(ev,n+".json"))); return d.get("result",d)
t=load("tick1"); cfg=load("llmcfg"); dec=t.get("decision")
if dec is None: print("FAIL the tick recorded no decision"); sys.exit(1)
db=json.loads(load("dbody1")["body"])
def tokens(text):
    r=urllib.request.Request(base+"/tokenize",json.dumps({"content":text,"parse_special":False}).encode(),{"Content-Type":"application/json"})
    return len(json.load(urllib.request.urlopen(r,timeout=10))["tokens"])
def out(ok,msg):
    print(("PASS " if ok else "FAIL ")+msg); return ok
ok=True
ok&=out(dec is not None and dec["answer"] in ("quiet","speak") and dec["ms"]>0 and t["requests"][:1]==["decision"],"the tick made the decision request first and recorded it (answer=%s, %s ms)"%(dec and dec["answer"],dec and dec["ms"]))
ok&=out(db["temperature"]==0 and db["temperature"]<cfg["temperature"],"the decision request is at the lowest temperature (%s), below the voice's (%s)"%(db["temperature"],cfg["temperature"]))
want=tokens("[quiet]")+tokens(dec["longestTag"])
ok&=out(db["max_tokens"]==want==dec["maxTokens"] and db["max_tokens"]<cfg["maxTokens"],"its max_tokens (%s) is the server's tokens of [quiet] plus the longest mood tag, and short"%db["max_tokens"])
ok&=out(bool(db.get("tools")) and ("logit_bias" in db or db.get("tool_choice")=="none"),"it offers the tools and allows no call (%s)"%("logit_bias" if "logit_bias" in db else db.get("tool_choice")))
ok&=out(db.get("chat_template_kwargs",{}).get("enable_thinking") is False,"thinking is off")
if dec["answer"]=="quiet":
    ok&=out(not turn and t["quiet"] and t["requests"]==["decision"],"quiet: no second request was sent")
else:
    tb=json.loads(load("body1")["body"])
    ok&=out(turn and t["requests"][:2]==["decision","turn"] and tb["temperature"]==cfg["temperature"] and tb["max_tokens"]==cfg["maxTokens"] and tb.get("stream") is True,"speak: the turn's streaming request followed at the voice's sampling (%s, max_tokens %s)"%(tb["temperature"],tb["max_tokens"]))
    r,paths=t["requests"],t["paths"]
    ok&=out(paths in (["first"],["first","retry"],["first","retry","lowTemp"]) and (t["suppressed"] or t["outcome"] in ("said","face") or t.get("reason")!="quiet" or paths==["first","retry","lowTemp"]),"a decided report is never dropped on the model's [quiet]: the turn was asked again and then at the lowest temperature (paths=%s, outcome=%s)"%(paths,t["outcome"]))
    ok&=out(t["outcome"] not in ("said","face") or (t.get("spokeVia") in ("first","retry","lowTemp") and t["spokeVia"]==paths[-1]),"the reply came by one of the three paths, the last one tried (spokeVia=%s)"%t.get("spokeVia"))
    ok&=out(r[0]=="decision" and r.count("lowTemp")==("lowTemp" in paths) and (("lowTemp" not in paths) or r[-1]=="lowTemp"),"the requests went decision first, the low-temperature one last and only on the third path (%s)"%r)
    if t["requests"].count("turn")==1: ok&=out(tb["messages"]==db["messages"],"the turn sent the same messages as the decision")
sys.exit(0 if ok else 1)
PY
python3 -I - "$EV/body1.json" "$ROOT/VolocalTests/Resources/perception-instruction.txt" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); d=d.get("result",d); body=json.loads(d["body"])
para=open(sys.argv[2]).read().strip()
msgs=body["messages"]
def text(m):
    c=m["content"]
    return c if isinstance(c,str) else "".join(p.get("text","") for p in c if isinstance(p,dict))
sysm=text(msgs[0]).rstrip(); last=[m for m in msgs if m["role"]=="user"][-1]
ok = msgs[0]["role"]=="system" and sysm.endswith(para) and text(last).startswith("Situation:") and msgs[-1]["role"]=="user" and msgs[-1] is last
print(("PASS " if ok else "FAIL ")+"the request: the system prompt ends with the perception paragraph, the last message is the user's 'Situation:' report")
sys.exit(0 if ok else 1)
PY
$D cmd wait_turn '{"timeout":120}' 130 > "$EV/wait1.json" 2>&1
c acts1 perception_acts '{}'
c win1 timeline_window '{}'
c state1 state
python3 -I - "$EV" <<'PY' || fail=1
import json,sys,os
ev=sys.argv[1]
def load(n):
    d=json.load(open(os.path.join(ev,n+".json"))); return d.get("result",d)
t=load("tick1"); acts=load("acts1")["acts"]; msgs=load("win1")["messages"]; st=load("state1")
sit=[i for i,m in enumerate(msgs) if m["role"]=="user" and m["text"].startswith("Situation:")]
if t["spoke"]:
    said=[a for a in acts if a["kind"]=="said"]
    i=sit[-1] if sit else -1
    ok = bool(said) and said[-1]["text"]==t["text"] and said[-1]["outcome"]=="pending" and i>=0 and i+1<len(msgs) and msgs[i+1]["role"]=="assistant" and st["pipeline"]["segmentsBegun"]>=1
    print(("PASS " if ok else "FAIL ")+"spoken: act said (pending) == the reply, the report is in the history right before the reply, the phone spoke it (segmentsBegun=%s)"%st["pipeline"]["segmentsBegun"])
elif t["quiet"]:
    ok = not acts and not sit
    print(("PASS " if ok else "FAIL ")+"quiet (%s): no act, the report is not in the history"%t.get("reason"))
else:
    face=[a for a in acts if a["kind"]=="face"]
    ok = bool(face) and face[-1]["text"]==t.get("face") and not [a for a in acts if a["kind"]=="said"]
    print(("PASS " if ok else "FAIL ")+"face only: act face, nothing said")
sys.exit(0 if ok else 1)
PY

echo "== an addressed utterance settles the pending act answered"
# The model decides whether it spoke: more reports (with a new overheard line each) until an act is pending, at most 3.
for i in 1 2 3; do
  c acts2 perception_acts '{}'
  python3 -I -c "import json;d=json.load(open('$EV/acts2.json'));d=d.get('result',d);raise SystemExit(0 if any(a['outcome']=='pending' for a in d['acts']) else 1)" && break
  c heard-$i perception_overheard "{\"text\":\"Did you see the news today number $i?\",\"speaker\":\"Lance\"}"
  c tick-more-$i perception_tick '{}' 150
  $D cmd wait_turn '{"timeout":120}' 130 > "$EV/wait-more-$i.json" 2>&1
done
c acts2 perception_acts '{}'
ck 'any(a["outcome"]=="pending" for a in r["acts2"]["acts"])' "an act is pending before the user speaks"
$D cmd inject_transcript '{"text":"yes, hello there, how are you"}' >/dev/null
$D cmd wait_turn '{"timeout":120}' 130 > "$EV/wait2.json" 2>&1
c acts3 perception_acts '{}'
ck 'not any(a["outcome"]=="pending" for a in r["acts3"]["acts"]) and [a["outcome"] for a in r["acts3"]["acts"] if a["outcome"]!="ignored"].count("answered")>=1 and len(r["acts3"]["acts"])==len(r["acts2"]["acts"])' "the pending act settled answered, no act was added by the user's turn"

echo "== a tick with nothing new settles nothing twice"
# A report starts only when no turn is running and the phone is not speaking (the reply of the user's turn may still be playing): wait for that.
for _ in $(seq 1 90); do
  c idle4 state '{}'
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["pipeline"]["state"]=="listening" else 1)' "$EV/idle4.json" && break
done
c tick2 perception_tick '{}' 150
$D cmd wait_turn '{"timeout":120}' 130 > "$EV/wait3.json" 2>&1
c acts4 perception_acts '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys,os
ev=sys.argv[1]
def load(n):
    d=json.load(open(os.path.join(ev,n+".json"))); return d.get("result",d)
t=load("tick2"); before=load("acts3")["acts"]; after=load("acts4")["acts"]
# Every act there was keeps its time and its outcome; an act the model added on this report (it may speak on any tick) is not one of the earlier acts.
later={a["time"]:a["outcome"] for a in after}
same=all(later.get(a["time"])==a["outcome"] for a in before) and len(after)>=len(before)
ok = t["sent"] and same
print(("PASS " if ok else "FAIL ")+"the second report left the earlier acts as they were (%d acts before, %d after)"%(len(before),len(after)))
sys.exit(0 if ok else 1)
PY
exit $fail
