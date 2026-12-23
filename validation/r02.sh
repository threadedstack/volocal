#!/usr/bin/env bash
# covers: Volocal/LLM/LLMRouter.swift Volocal/LLM/FallbackCoordinator.swift Volocal/LLM/LLMManager.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/SentenceBuffer.swift Volocal/App/RouteStatus.swift scripts/sse-chaos-proxy.py scripts/mac-llm-server.sh
# serial-audio
# R02 on-device check (iPhone, Mac llama-server over the tailnet): the remote-preferred route and every fallback
# reason of the R3-5 matrix, each its own turn with its own evidence line and the exact `[route] fallback reason=`:
#   (a) normal -> remote          (b) connect refused -> network      (c) first-token timeout -> timeout
#   (d) mid-stream stall -> midstream (after segment 0 began; local continuation, gap_ms <= 2.5 s, no repeated sentence)
#   (e) 401 -> http4xx, 500 -> http5xx   (f) cut without terminator -> truncated   (g) reasoning only -> reasoning_budget (~8 s)
# plus the always-visible fallback glyph (screenshot R02-chip.png, drawer closed).
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the current build. Evidence -> docs/ai/evidence/R02/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
EV="$ROOT/docs/ai/evidence/R02"; mkdir -p "$EV" build/evidence; rm -f "$EV"/*.json "$EV"/*.log "$EV"/*.txt
HOSTIP=100.119.72.125
BASE="http://$HOSTIP:8080/v1"
fail() { echo "FAIL: $*" >&2; exit 1; }
PIDS=()
cleanup() {
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null; done
  $D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null 2>&1
  $D cmd set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}" >/dev/null 2>&1
}
trap cleanup EXIT

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
curl -sf "$BASE/models" >/dev/null || fail "Mac llama-server not reachable at $BASE"
$D deploy > "$EV/deploy.log" 2>&1 || fail "deploy"
$D cmd wait_ready '{"timeout":240}' 260 > "$EV/00-ready.json" || fail "app not ready"
$D cmd set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}' > "$EV/00-mode.json" || fail "set_llm_mode"
$D cmd set_persona '{"name":"Default"}' > /dev/null 2>&1

N=0
# run_case <name> <prompt> <baseURL-or-proxy-args...>
#   proxy args: anything starting with "--" starts a chaos proxy with those args; "dead" uses a closed port; "plain" = the server.
run_case() {
  local name="$1" prompt="$2"; shift 2
  local url="$BASE" pid=""
  N=$((N + 1)); local port=$((8090 + N))
  if [ "${1:-}" = dead ]; then url="http://$HOSTIP:8099/v1"
  elif [ "${1:-}" != plain ]; then
    python3 scripts/sse-chaos-proxy.py --listen-host "$HOSTIP" --listen-port "$port" --upstream "http://$HOSTIP:8080" "$@" 2> "$EV/$name-proxy.log" &
    pid=$!; PIDS+=("$pid"); sleep 1
    url="http://$HOSTIP:$port/v1"
  fi
  $D cmd set_remote "{\"baseURL\":\"$url\",\"modelName\":\"local\"}" > /dev/null || fail "set_remote $name"
  $D cmd reset_route > /dev/null; $D cmd reset_chat > /dev/null
  python3 -I -c 'import json,sys;print(json.dumps({"text":sys.argv[1]}))' "$prompt" > "$EV/$name-args.json"
  $D cmd inject_transcript "$(cat "$EV/$name-args.json")" > "$EV/$name-inject.json" || fail "inject $name"
  $D cmd wait_turn '{"timeout":120}' 130 > "$EV/$name-turn.json" || fail "$name: turn did not finish"
  $D state > "$EV/$name-state.json"
  $D logs "r02-$name" 150 > /dev/null || true
  cp "build/evidence/r02-$name.log" "$EV/$name.log" 2>/dev/null || fail "$name: no log"
  [ -n "$pid" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }
  echo "case $name done"
}

# Asserts on a case's log/state. usage: check <name> <python expr over L (log text), S (state.llm), T (assistant text), after (fallback after_ms or -1)>
check() {
  python3 -I - "$EV" "$1" "$2" "$3" <<'PY' || exit 1
import json,re,sys
ev,name,expr,msg=sys.argv[1:5]
L=open(f"{ev}/{name}.log").read()
# The device log tail still holds the previous cases: only this case's turn (from its last "[turn] begin") counts.
L=L[L.rfind("[turn] begin"):] if "[turn] begin" in L else L
st=json.load(open(f"{ev}/{name}-state.json")); st=st.get("result",st)
S=st["llm"]; U=st["ui"]
t=json.load(open(f"{ev}/{name}-turn.json")); T=t.get("result",t)
T=T if isinstance(T,str) else json.dumps(T)
m=re.search(r"fallback reason=(\S+) after_ms=(\d+)",L)
reason=m.group(1) if m else None; after=int(m.group(2)) if m else -1
def idx(p):
    m=re.search(p,L); return m.start() if m else -1
ok=bool(eval(expr))
print(("PASS " if ok else "FAIL ")+name+": "+msg)
open(f"{ev}/{name}.txt","w").write(("PASS " if ok else "FAIL ")+msg+f" reason={reason} after_ms={after}\n")
sys.exit(0 if ok else 1)
PY
}
nodup() { # the first 20 chars of the final reply appear once
  python3 -I - "$EV/$1-turn.json" <<'PY' || exit 1
import json,sys
t=json.load(open(sys.argv[1])); T=t.get("result",t)
T=T if isinstance(T,str) else json.dumps(T)
p=T[:20]; assert len(T)>20 and T.count(p)==1, f"repeated 20-char prefix: {T!r}"
print("PASS no repeated sentence:", T[:60].replace("\n"," "))
PY
}

# (a) normal turn: remote answers, no fallback
run_case a-normal "Say hello in five words." plain
check a-normal 'reason is None and "mode=remotePreferred try=remote" in L and "done route=remote" in L and S["lastRoute"]=="remote" and S["backend"]=="router" and U["route"]=="ok" and U["chip"]=="Remote"' "remote answers, lastRoute=remote, chip Remote"

# (b) connect refused
run_case b-connect "Say hello in five words." dead
check b-connect 'reason=="network" and S["lastRoute"]=="local(fallback)" and U["route"]=="fallback" and U["chip"]=="Fallback: local" and len(T)>3' "connection refused -> fallback reason=network, answered locally"

# (c) first-token timeout (proxy delays the request 4 s; budget 2.5 s)
run_case c-timeout "Say hello in five words." --first-byte-delay-ms 4000
check c-timeout 'reason=="timeout" and 2300<=after<=3600 and S["lastRoute"]=="local(fallback)" and len(T)>3' "first token later than the 2.5 s budget -> reason=timeout after ~2.5 s"

# (d) mid-stream stall after the first segment began playing (2 attempts: the cut must land after segment 0 began)
for try in 1 2; do
  run_case d-stall "Tell me a long story." --stall-after-chars 110
  python3 -I - "$EV/d-stall.log" <<'PY' && break
import re,sys
L=open(sys.argv[1]).read()
a=L.find("[tts] start seg=0"); b=L.find("fallback reason=midstream")
sys.exit(0 if a>=0 and b>a else 1)
PY
done
check d-stall 'reason=="midstream" and idx(r"\[tts\] start seg=0")>=0 and idx(r"\[tts\] start seg=0")<idx(r"fallback reason=midstream") and "local-continue prefix_chars=" in L and S["lastRoute"]=="local(fallback)"' "stall after audio began -> reason=midstream, local-continue (no restart)"
check d-stall 're.search(r"\[route\] gap_ms=(\d+)",L) and int(re.search(r"\[route\] gap_ms=(\d+)",L).group(1))<=2500' "gap_ms <= 2500 ms"
nodup d-stall

# (e) HTTP errors
run_case e-401 "Say hello in five words." --status 401
check e-401 'reason=="http4xx" and len(T)>3 and U["chip"]=="Fallback: local"' "401 -> reason=http4xx (config error), local answer"
run_case e-500 "Say hello in five words." --status 500
check e-500 'reason=="http5xx" and len(T)>3 and U["chip"]=="Fallback: local"' "500 -> reason=http5xx, local answer"
# Fallback glyph on the face with the drawer CLOSED.
# (the real state left by the 500 case above; nothing is simulated)
$D state > "$EV/chip-state.json"
python3 -I - "$EV/chip-state.json" <<'PY' || exit 1
import json,sys
s=json.load(open(sys.argv[1])); s=s.get("result",s); u=s["ui"]
assert u["drawerVisible"] is False and u["statusDot"] is True and u["chip"]=="Fallback: local", u
print("PASS drawer closed, status dot on, chip Fallback: local")
PY
$D shot R02-chip > /dev/null && cp build/evidence/R02-chip.png "$EV/R02-chip.png" || fail "screenshot R02-chip"

# (f) stream ends without a terminator
run_case f-truncated "Tell me a long story." --cut-after-chars 90
check f-truncated 'reason=="truncated" and len(T)>3 and S["lastRoute"]=="local(fallback)"' "cut without [DONE] -> reason=truncated"
nodup f-truncated

# (g) reasoning only: the 8 s reasoning budget (not the 2.5 s one)
run_case g-reasoning "Say hello in five words." --reasoning-only
check g-reasoning 'reason=="reasoning_budget" and 7500<=after<=9800 and "remote thinking" in L and len(T)>3' "reasoning-only remote -> reason=reasoning_budget at ~8 s"

echo "R02 on-device check passed; evidence in docs/ai/evidence/R02/"
