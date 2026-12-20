#!/usr/bin/env bash
# covers: Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/SSEParser.swift Volocal/LLM/LLMManager.swift Volocal/Debug/HarnessCommands.swift
# serial-audio
# R01 on-device validation: the app streams a real reply from the Mac llama-server over the tailnet (cleartext
# http to 100.119.72.125), speaks it, and closes the socket when the turn is cancelled.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/R01; mkdir -p "$EV" build/evidence
BASE=http://100.119.72.125:8080
MACLOG=build/evidence/mac-llm.log

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null

scripts/device.sh deploy > "$EV/deploy.log" 2>&1
APP=$(find build/DerivedData -path '*Debug-iphoneos/Volocal.app/Info.plist' | head -1)
plutil -p "$APP" | grep -E "NSAllowsArbitraryLoads|NSLocalNetworkUsageDescription" | tee "$EV/plist.txt"
grep -q 'NSAllowsArbitraryLoads" => true' "$EV/plist.txt"
grep -q NSLocalNetworkUsageDescription "$EV/plist.txt"
scripts/device.sh cmd wait_ready '{"timeout":180}' 200 > /dev/null

scripts/device.sh cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" > "$EV/set_remote.json"
scripts/device.sh cmd set_llm_mode '{"mode":"remoteOnly"}' > "$EV/set_llm_mode.json"

# 1. A full turn through the remote server.
scripts/device.sh cmd reset_chat > /dev/null
posts0=$(grep -c "processing task, is_child = 0" "$MACLOG" || true)
scripts/device.sh cmd inject_transcript '{"text":"Say hello in five words."}' > /dev/null
scripts/device.sh cmd wait_turn '{"timeout":90}' 100 | tee "$EV/turn-reply.json"
scripts/device.sh state > "$EV/state.json"
python3 - "$EV/state.json" <<'PY'
import json,sys
s=json.load(open(sys.argv[1])); s=s.get("result",s); llm=s["llm"]
r=llm["remote"]
assert llm["backend"]=="remote", llm["backend"]
assert r["outcome"]=="ok" and r["tokens"]>0 and r["ttftMs"]>0 and r["connectMs"]>0, r
print("remote turn ok", r)
PY
posts1=$(grep -c "processing task, is_child = 0" "$MACLOG" || true)
[ "$posts1" -gt "$posts0" ]
grep "processing task" "$MACLOG" | tail -3 > "$EV/server-post.log"
scripts/device.sh logs r01-turn 600 > /dev/null || true
grep -h "\[llm.remote\] connect" build/evidence/r01-turn.log | tail -1 | tee "$EV/connect-line.txt"
grep -q "ttft_ms=" "$EV/connect-line.txt"

# 2. Cancel mid-reply: the app logs it and the server sees the client go away.
cancels0=$(grep -c "stop: cancel task" "$MACLOG" || true)
scripts/device.sh cmd inject_transcript '{"text":"Tell me a long story about a dragon, at least twenty sentences."}' > /dev/null
for _ in $(seq 60); do [ "$(grep -c "processing task, is_child = 0" "$MACLOG" || true)" -gt "$posts1" ] && break; sleep 0.25; done
sleep 1
scripts/device.sh cmd reset_chat > /dev/null
scripts/device.sh logs r01-cancel 600 > /dev/null || true
grep -h "\[llm.remote\] cancelled" build/evidence/r01-cancel.log | tail -1 | tee "$EV/cancel-line.txt"
grep -q cancelled "$EV/cancel-line.txt"
sleep 1
tail -40 "$MACLOG" > "$EV/server-after-cancel.log"
for _ in $(seq 20); do [ "$(grep -c "stop: cancel task" "$MACLOG" || true)" -gt "$cancels0" ] && break; sleep 0.25; done
[ "$(grep -c "stop: cancel task" "$MACLOG" || true)" -gt "$cancels0" ]   # server saw the client close
scripts/device.sh cmd set_llm_mode '{"mode":"localOnly"}' > /dev/null
