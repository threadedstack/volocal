#!/usr/bin/env bash
# covers: Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMRouter.swift Volocal/Vision/VisionImage+JPEG.swift scripts/mac-llm-server.sh
# serial-audio
# V06 on-device validation (iPhone, Mac llama-server over the tailnet): images and frames reach the remote LLM.
# DEPS (do not run before they land): V02 (local images, the fallback answer), V03 (camera_source / camera_mode
# harness commands, capture), V04 (`[look]` parsing + instruction line), V05 (continuous frames, remoteOnly
# frame handling). Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/V06/.
#   (a) remotePreferredWithLocalFallback + camera_source red-circle + "what color is the thing I'm holding?"
#       -> `[look] capture`, llm.backend=remote, reply names red                      (V06-remote-look.json)
#   (b) continuous, red then blue fixtures, "what changed in front of you?" -> remote reply names both (V06-remote-frames.json)
#   (c) remoteOnly + the real sensor, "what do you see?" -> remote reply            (V06-remote-realcam.json)
#   (d) Mac server restarted WITHOUT the projector -> the same request is answered locally,
#       log `[route] fallback reason=http5xx` (llama-server answers 500 "image input is not supported") (V06-fallback.json)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
EV="$ROOT/docs/ai/evidence/V06"; mkdir -p "$EV" build/evidence build/utterances
HOSTIP=100.119.72.125
BASE="http://$HOSTIP:8080/v1"
die() { echo "FAIL: $*" >&2; exit 1; }   # setup that no step can run without
fail() { echo "FAIL: $*" >&2; }            # a step failing: the others still run
rc=0
cleanup() {
  $D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null 2>&1
  scripts/mac-llm-server.sh restart >/dev/null 2>&1   # back to the projector default
}
trap cleanup EXIT

push() { $D push "$1" "Documents/harness/vision/$(basename "$1")" >/dev/null || die "push $1"; }
# The app's per-launch file log, flushed and pulled; prints its line count / copies the lines after <mark> to the turn's log evidence.
latest_log() { $D cmd log_flush >/dev/null 2>&1; rm -rf "$ROOT/build/evidence/v06-logs"; $D logpull v06-logs >/dev/null 2>&1; ls "$ROOT"/build/evidence/v06-logs/*.log 2>/dev/null | sort | tail -1; }
log_lines() { local f; f="$(latest_log)"; [ -n "$f" ] && wc -l < "$f" | tr -d ' ' || echo 0; }
pull_log() { local f; f="$(latest_log)"; [ -n "$f" ] || { fail "$1: no log"; return 1; }; tail -n +"$(( $2 + 1 ))" "$f" > "$EV/$1.log"; [ -s "$EV/$1.log" ] || { fail "$1: empty log"; return 1; }; }
ask() {  # ask <name> <utterance>  -> state + log evidence
  local name="$1" text="$2"
  $D cmd reset_route >/dev/null; $D cmd reset_chat >/dev/null
  local mark; mark="$(log_lines)"
  local aiff; aiff="$(scripts/make-utterance.sh "$text" --gap-ms 300 --out "build/utterances/v06-$name.aiff")"
  $D push "$aiff" "Documents/$(basename "$aiff")" >/dev/null || { fail "push utterance $name"; return 1; }   # inject_audio reads it from the app's Documents
  $D cmd inject_audio "{\"path\":\"$(basename "$aiff")\"}" 90 > "$EV/$name-inject.json" || { fail "inject $name"; return 1; }
  local turn_ok=1
  $D cmd wait_turn '{"timeout":120}' 130 > "$EV/$name-turn.json" || turn_ok=0
  $D state > "$EV/$name-state.json"
  # The log of this turn comes from the app's file log sink (the persistent per-launch file: the OSLog export came back empty after
  # a slow fallback turn), cut at where it stood before the request, and kept even when the turn failed.
  pull_log "$name" "$mark" || return 1
  [ $turn_ok = 1 ] || { fail "$name: turn did not finish"; return 1; }
}
# step <name> <utterance> <expr>: ask, then check; a failing step is reported and the rest still run
step() { ask "$1" "$2" && check "$1" "$3" || rc=1; }
# check <name> <python expr over S (state json), L (log text), T (last assistant text, lowercase)>
check() {
  python3 -I - "$EV" "$1" "$2" <<'PY' || return 1
import json,sys
ev,name,expr=sys.argv[1:4]
S=json.load(open(f"{ev}/{name}-state.json")); S=S.get("result",S); L=open(f"{ev}/{name}.log").read()
hist=S.get("pipeline",{}).get("history",[])
T=next((m["text"].lower() for m in reversed(hist) if m["role"]=="assistant"),"")
ok=eval(expr)
json.dump({"name":name,"ok":bool(ok),"assistant":T},open(f"{ev}/V06-{name}.json","w"),indent=1)
print(("PASS " if ok else "FAIL ")+name,"->",T[:120]); sys.exit(0 if ok else 1)
PY
}

scripts/mac-llm-server.sh restart >/dev/null 2>&1 || die "mac server (projector)"
curl -s "$BASE/models" | grep -q multimodal || die "server has no projector"
$D deploy > "$EV/deploy.log" 2>&1 || die "deploy"
$D cmd wait_ready '{"timeout":240}' 260 > "$EV/00-ready.json" || die "app not ready"
$D cmd set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}" >/dev/null
for f in red-circle blue-square; do push VolocalTests/Resources/vision/$f.png; done

$D cmd set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}' >/dev/null
$D cmd camera '{"force":true,"mode":"onRequest"}' 240 >/dev/null   # the look tool exists only while the camera is on request or continuous
$D cmd camera_source '{"files":["red-circle.png"]}' >/dev/null
step remote-look "what color is the thing I'm holding?" 'S["tools"]["calls"]>=1 and "look" in json.dumps(S["tools"]["lastSteps"]) and S["llm"]["activeRoute"]=="remote" and "red" in T'

$D cmd camera '{"force":true,"mode":"continuous","intervalMs":1000}' 240 >/dev/null
$D cmd camera_source '{"files":["red-circle.png","blue-square.png"],"cycleMs":1500}' >/dev/null
step remote-frames "what changed in front of you?" 'S["llm"]["activeRoute"]=="remote" and "red" in T and "blue" in T'

$D cmd camera '{"force":true,"mode":"onRequest"}' 240 >/dev/null
$D cmd camera_source '{}' >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
step remote-realcam "what do you see?" 'S["llm"]["activeRoute"]=="remote" and len(T)>0'

VOLOCAL_LLM_MMPROJ=none scripts/mac-llm-server.sh restart >/dev/null 2>&1 || die "mac server (no projector)"
$D cmd set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}' >/dev/null
$D cmd camera_source '{"files":["red-circle.png"]}' >/dev/null
step fallback "what color is the thing I'm holding?" '"[route] fallback reason=http" in L and S["llm"]["activeRoute"]!="remote" and "red" in T'
[ $rc = 0 ] && echo "V06 on-device validation: all steps passed" || echo "V06 on-device validation: FAILED (see the FAIL lines above)"
exit $rc
