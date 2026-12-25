#!/usr/bin/env bash
# C02 (context plan 4.4): the remote path rebuilds nothing. The request is cut to its window per request by the fitter (C03 part 2), the request bytes
# before the cut stay identical from turn to turn between steps (the server's prefix cache is kept), and a step is due when `free < e` with `B` = 0.
# The remote window is what the Mac's llama-server reports (`/props`).
# covers: Volocal/LLM/ContextBudget.swift Volocal/LLM/ContextBudgetReader.swift Volocal/LLM/BackgroundWork.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMRouter.swift
# covers: Volocal/Debug/HarnessCommandsBackground.swift Volocal/Debug/HarnessCommandsBudget.swift scripts/mac-llm-server.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet. Evidence -> docs/ai/evidence/C02/remote-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C02"; mkdir -p "$EV"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
c() { local n="$1"; shift; $D cmd "$@" > "$EV/remote-$n.json" 2>&1; }
ckr() { python3 -I - "$EV/remote-$1.json" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2])); print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer"; exit 1; }
phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
$D ensure >/dev/null 2>&1
read -r WANT WANTFP < "$ROOT/build/c01-installed.identity" 2>/dev/null || WANT=""
[ -n "$WANT" ] && [ "$(phone_identity)" = "$WANT" ] && [ "$(scripts/review.sh fingerprint)" = "$WANTFP" ] || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c settings0 get_settings
MODE0="$(python3 -I -c "import json;d=json.load(open('$EV/remote-settings0.json'));print(d.get('result',d)['llm']['mode'])")"
REMOTE0="$(python3 -I -c "import json;d=json.load(open('$EV/remote-settings0.json'));print(json.dumps(d.get('result',d)['llm']['remote']))")"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd set_remote "$REMOTE0" >/dev/null 2>&1; $D cmd set_llm_mode "{\"mode\":\"$MODE0\"}" >/dev/null 2>&1
  exit $rc
}
trap restore EXIT
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
$D cmd reset_chat >/dev/null
c win0 budget_state '{"refresh":true}'
ckr win0 'r["path"]=="remote" and r["windowSource"]=="server"' "the remote window is the one the server reports ($(python3 -I -c "import json;d=json.load(open('$EV/remote-win0.json'));print(d.get('result',d)['n'])"))"

# A conversation longer than the server's window: whole exchanges seeded, then real turns through the server.
EXCH="$(python3 -I - "$EV/remote-win0.json" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(int(r["H"]*1.5)//(2*60)+2)   # more than the window holds: the request must be cut
PY
)"
c seed bg_seed "{\"exchanges\":$EXCH,\"messageTokens\":60}"
c win1 budget_state '{}'
c t1 timeline_turn '{"text":"Say hello in one short sentence.","timeout":120}' 140
c b1 last_remote_body '{}'
c t2 timeline_turn '{"text":"And one small thing about the number two, in one short sentence.","timeout":120}' 140
c b2 last_remote_body '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/remote-{n}.json")))
b1,b2=json.loads(ld("b1")["body"]),json.loads(ld("b2")["body"])
w=ld("win1")
m1,m2=b1["messages"],b2["messages"]
common=0
while common<min(len(m1),len(m2)) and m1[common]==m2[common]: common+=1
ok=True
def gate(name,c,detail=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+name+(" "+detail if detail else ""))
gate("the request is cut to the window per request (fewer messages than the conversation holds)",len(m2)<int(w["history"]["messages"]),"%d sent of %s held"%(len(m2),w["history"]["messages"]))
# Between steps the bytes before the cut are the same turn to turn: the second request starts with the whole first one but for its own new messages.
gate("the request bytes before the cut are identical from turn to turn (the server's prefix cache is kept)",common>=len(m1)-1 and common>1,"%d of %d messages equal"%(common,len(m1)))
sys.exit(0 if ok else 1)
PY
# The step on the remote path: B = 0, due when free < e, and every covered exchange moves.
c step step_state '{"path":"remote"}'
ckr step 'r["plan"]["build"]==0 and r["plan"]["due"]==(r["free"]<r["e"]) and r["path"]=="remote"' "the remote step runs with B = 0 and is due exactly when free < e (free $(python3 -I -c "import json;d=json.load(open('$EV/remote-step.json'));r=d.get('result',d);print(r['free'],'e',round(r['e']))"))"
# Without the server's report the local n is the window.
$D cmd set_remote "{\"baseURL\":\"http://100.119.72.125:9/v1\",\"modelName\":\"local\"}" >/dev/null
c win2 budget_state '{"refresh":true}'
ckr win2 'r["windowSource"] in ("local","planned") and r["n"]==r["localN"]' "with the server's report gone the local n is the window"
exit $fail
