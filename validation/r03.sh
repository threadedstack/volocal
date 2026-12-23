#!/usr/bin/env bash
# covers: Volocal/LLM/RemoteDiagnostics.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/App/SettingsStore.swift Volocal/Debug/HarnessCommands.swift scripts/mac-llm-server.sh
# serial-audio
# R03 on-device validation: Test connection and the model list reach the Mac llama-server over the tailnet, a dead
# port gives a failing result with an error, and the original config is restored.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/R03; mkdir -p "$EV" build/evidence
BASE=http://100.119.72.125:8080/v1

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/models" >/dev/null
{ tailscale status 2>/dev/null || /usr/local/bin/tailscale status; } | grep -E "lances-macbook-pro|iphone-13-pro-max" > "$EV/tailscale-status.txt"
grep -q lances-macbook-pro "$EV/tailscale-status.txt"; grep -q iphone-13-pro-max "$EV/tailscale-status.txt"
! grep -E "iphone-13-pro-max.*offline" "$EV/tailscale-status.txt"

scripts/device.sh deploy > "$EV/deploy.log" 2>&1
scripts/device.sh cmd wait_ready '{"timeout":180}' 200 > /dev/null
trap 'scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE\"}" >/dev/null 2>&1 || true' EXIT

scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}" > "$EV/R03-set_remote.json"
scripts/device.sh cmd test_remote > "$EV/R03-test_remote.json"
scripts/device.sh cmd list_remote_models > "$EV/R03-list_remote_models.json"
scripts/device.sh cmd set_remote '{"baseURL":"http://100.119.72.125:9999/v1"}' > /dev/null
scripts/device.sh cmd test_remote '{"timeout":6}' > "$EV/R03-test_remote-dead.json"
scripts/device.sh cmd set_remote '{"baseURL":"ftp://x"}' > "$EV/R03-set_remote-bad.json" 2>&1 || true
scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE\"}" > /dev/null

# Through the Mac-side SSE chaos proxy (R04): transparent pass-through reaches the server, an injected 401 is reported.
PXLOG=build/evidence/r03-proxy.log
python3 scripts/sse-chaos-proxy.py --listen-host 100.119.72.125 --listen-port 8081 --upstream http://100.119.72.125:8080 2> "$PXLOG.pass" &
P1=$!
python3 scripts/sse-chaos-proxy.py --listen-host 100.119.72.125 --listen-port 8082 --upstream http://100.119.72.125:8080 --status 401 2> "$PXLOG.401" &
P2=$!
trap 'kill $P1 $P2 2>/dev/null; scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE\"}" >/dev/null 2>&1 || true' EXIT
sleep 1
scripts/device.sh cmd set_remote '{"baseURL":"http://100.119.72.125:8081/v1"}' > /dev/null
scripts/device.sh cmd test_remote '{"probe":true}' > "$EV/R03-test_remote-proxy.json"
scripts/device.sh cmd set_llm_mode '{"mode":"remoteOnly"}' > /dev/null
scripts/device.sh cmd reset_chat > /dev/null
scripts/device.sh cmd inject_transcript '{"text":"Say hello in five words."}' > /dev/null
scripts/device.sh cmd wait_turn '{"timeout":90}' 100 > "$EV/R03-turn-via-proxy.json"
scripts/device.sh state > "$EV/state-proxy.json"
scripts/device.sh cmd set_llm_mode '{"mode":"localOnly"}' > /dev/null
scripts/device.sh cmd set_remote '{"baseURL":"http://100.119.72.125:8082/v1"}' > /dev/null
scripts/device.sh cmd test_remote > "$EV/R03-test_remote-401.json"
cp "$PXLOG.pass" "$EV/proxy-pass.log"; cp "$PXLOG.401" "$EV/proxy-401.log"
grep -q "/models" "$EV/proxy-pass.log"; grep -c "chat/completions" "$EV/proxy-pass.log" | grep -qv "^[01]$"   # probe POST + streamed turn POST
scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE\"}" > /dev/null
scripts/device.sh logs r03 300 > /dev/null || true
grep -h "\[remote.test\]" build/evidence/r03.log | tail -3 | tee "$EV/remote-test.log"

python3 - "$EV" <<'PY'
import json,sys
d=sys.argv[1]
def j(n):
    s=json.load(open(f"{d}/{n}")); return s.get("result",s)
ok=j("R03-test_remote.json")
assert ok["ok"] is True and ok["modelCount"]>=1 and ok["latencyMs"]>0, ok
m=j("R03-list_remote_models.json")["models"]
assert m and m[0]["id"]=="local" and m[0].get("nCtx",0)>0, m
dead=j("R03-test_remote-dead.json")
assert dead["ok"] is False and dead.get("error"), dead
bad=open(f"{d}/R03-set_remote-bad.json").read()
assert "ftp" in bad or "scheme" in bad.lower() or "error" in bad.lower(), bad
px=j("R03-test_remote-proxy.json")
assert px["ok"] is True and px["probeOk"] is True and px["modelCount"]>=1, px
st=json.load(open(f"{d}/state-proxy.json")); st=st.get("result",st)
r=st["llm"]["remote"]
assert r["outcome"]=="ok" and r["tokens"]>0, r
u=j("R03-test_remote-401.json")
assert u["ok"] is False and u["reason"]=="http4xx", u
print("R03 ok:", ok, "| dead:", dead["reason"])
PY
grep -q "ok=true" "$EV/remote-test.log"; grep -q "ok=false" "$EV/remote-test.log"
