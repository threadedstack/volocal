#!/usr/bin/env bash
# Perception mode loads no local chat model and no vision projector, and the remote Mac model answers (spec K): switching the mode in frees the model and
# the projector at once, a relaunch in the mode loads neither, a spoken turn gets a spoken reply from the remote server, and switching back loads the
# selected model again. Restores the phone's mode and remote settings.
# covers: Volocal/LLM/LocalModelPolicy.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LLMRouter.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/Pipeline/VoicePipeline.swift
# covers: Volocal/App/VolocalApp.swift Volocal/Vision/VisionCoordinator.swift scripts/mac-llm-server.sh Volocal/Models/ModelSelector.swift Volocal/Persona/PersonaStore.swift Volocal/Debug/HarnessCommands.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's V5 llama-server on the tailnet (the trained 9B is not served yet; the path is the same).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/MIND"; mkdir -p "$EV" "$ROOT/build/utterances"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
j() { python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));r=d.get('result',d);print(eval(sys.argv[2]))" "$EV/$1.json" "$2" 2>/dev/null; }
curl -sf --max-time 5 "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer at $BASE"; exit 1; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":300}' 320
ck "$EV/00-ready.json" 'r["ready"]' "the app is ready after launch"
c 00-settings get_settings
CAM0="$(j 00-settings "r['camera']['mode']")"
MODE0="$(j 00-settings "r['llm']['mode']")"; REMOTE0="$(j 00-settings "__import__('json').dumps(r['llm']['remote'])")"
LISTEN=0
restore() {
  $D cmd remove_file '{"path":"mind-hello.aiff"}' >/dev/null 2>&1
  [ $LISTEN = 1 ] && $D cmd toggle_listening >/dev/null 2>&1
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"${CAM0:-off}\"}" >/dev/null 2>&1
  $D cmd set_remote "$REMOTE0" >/dev/null 2>&1; $D cmd set_llm_mode "{\"mode\":\"$MODE0\"}" >/dev/null 2>&1
}
trap restore EXIT
$D cmd set_llm_mode '{"mode":"localOnly"}' >/dev/null
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
# loaded: the model is resident in this mode (wait for it: switching back loads it the way a launch would)
await_loaded() {   # name want(True|False)
  for _ in $(seq 1 90); do
    c "$1" state '{}'
    [ "$(j "$1" "r['llm']['isModelLoaded']")" = "$2" ] && return 0
  done
  return 0
}
await_loaded 01-local True
ck "$EV/01-local.json" 'r["llm"]["isModelLoaded"] and r["llm"]["backend"]=="local"' "local only: the model is loaded and answers locally"
echo "== the vision projector is freed with the model"
$D cmd set_setting '{"key":"camera.mode","value":"onRequest"}' >/dev/null
for _ in $(seq 1 60); do c 01-vision vision_state '{}'; [ "$(j 01-vision "r['loaded']")" = "True" ] && break; done
ck "$EV/01-vision.json" 'r["loaded"]' "local only with the camera on: the vision projector is loaded"
FP_LOCAL="$(j 01-vision "r['footprintMB']")"

echo "== switching into perception frees the model and the projector"
c 02-mode set_setting '{"key":"llm.mode","value":"perception"}'
await_loaded 02-in False
ck "$EV/02-in.json" 'not r["llm"]["isModelLoaded"] and r["llm"]["backend"]=="remote" and not r["vision"]["loaded"]' "perception: no model loaded, backend remote, no projector"
FP_IN="$(j 02-in "r['memory']['footprintMB']")"
python3 -I -c "import sys;a,b=float(sys.argv[1]),float(sys.argv[2]);ok=b<a-100;print(('PASS ' if ok else 'FAIL ')+'the footprint dropped from %.0f to %.0f MB'%(a,b));sys.exit(0 if ok else 1)" "$FP_LOCAL" "$FP_IN" || fail=1

echo "== a relaunch in perception loads neither"
$D launch > "$EV/relaunch.log" 2>&1
c 03-ready wait_ready '{"timeout":300}' 320
ck "$EV/03-ready.json" 'r["ready"]' "the app is ready after the relaunch"
c 03-state state '{}'
ck "$EV/03-state.json" 'r["settings"]["llm"]["mode"]=="perception" and not r["llm"]["isModelLoaded"] and r["llm"]["backend"]=="remote" and not r["vision"]["loaded"] and r["llm"]["contextSize"]==0' "relaunched in perception: no model, no projector, remote backend"
ck "$EV/03-state.json" 'r["llm"]["backendReady"]' "the remote backend is ready"
FP_BOOT="$(j 03-state "r['memory']['footprintMB']")"
python3 -I -c "import sys;a,b=float(sys.argv[1]),float(sys.argv[2]);ok=b<a-100;print(('PASS ' if ok else 'FAIL ')+'the footprint without the model is %.0f MB, below %.0f MB with it'%(b,a));sys.exit(0 if ok else 1)" "$FP_LOCAL" "$FP_BOOT" || fail=1

echo "== a spoken turn is answered by the remote server"
scripts/make-utterance.sh "Hello there, how are you doing today?" --gap-ms 300 --rate 150 --out build/utterances/mind-hello.aiff >/dev/null
$D put build/utterances/mind-hello.aiff Documents/mind-hello.aiff >/dev/null 2>&1
c 04-listen toggle_listening '{}'; LISTEN=1
ck "$EV/04-listen.json" 'r=="listening"' "the pipeline is listening"
# In perception mode a final is an ordinary turn only while the companion has spoken since the last report (spec K): the companion speaks first, once the
# loop has no report pending or in flight, so that no report is built after it and before the words.
wait_ps() {   # <harness command> <python predicate over its result> <seconds>
  local t0=$SECONDS
  while :; do
    $D cmd "$1" > "$EV/04-ps.json" 2>&1
    python3 -I - "$EV/04-ps.json" "$2" <<'PY' && return 0
import json,sys
try: d=json.load(open(sys.argv[1])); r=d.get("result",d)
except Exception: sys.exit(1)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
    [ $((SECONDS-t0)) -ge "$3" ] && return 1
  done
}
wait_ps state 'not r["perception"]["loop"]["eventPending"] and not r["perception"]["loop"]["inFlight"]' 180 || { echo "FAIL the perception loop never went quiet"; fail=1; }
c 04-say inject_assistant '{"text":"[happy] Hello, I am here."}'
wait_ps perception_state 'r["addressed"]' 60 || { echo "FAIL the companion having spoken did not make the next final addressed"; fail=1; }
wait_ps state 'r["pipeline"]["state"]=="listening"' 60 || { echo "FAIL the pipeline is not listening after the companion spoke"; fail=1; }
c 04-before state '{}'
# A perception report may follow the exchange a moment after its end (the loop reports on events) and starts the next turn, which resets the per-turn speech
# count and adds its own `Situation:` row: the reply is judged on the snapshots taken while the turn runs, one row added by the user's words.
rm -f "$EV"/04-snap-*.json; touch "$EV/04-snapping"
( n=0; while [ -f "$EV/04-snapping" ]; do n=$((n+1)); $D cmd state '{}' > "$EV/04-snap-$n.json" 2>&1; done ) &
SNAPPER=$!
c 04-inject inject_audio '{"path":"mind-hello.aiff"}' 60
c 04-wait wait_turn '{"timeout":200}' 210
rm -f "$EV/04-snapping"; wait $SNAPPER 2>/dev/null
c 04-state state '{}'
ck "$EV/04-wait.json" 'isinstance(r,str) and len(r.split())>=1' "the turn ended with a reply: $(j 04-wait 'repr(r)[:120]')"
python3 -I - "$EV/04-before.json" "$EV" <<'PY' || fail=1
import json,sys,glob
a=json.load(open(sys.argv[1])); a=a.get("result",a)
users=lambda s: sum(1 for m in s["pipeline"]["history"] if m["role"]=="user")
snaps=[]
for f in sorted(glob.glob(sys.argv[2]+"/04-snap-*.json"), key=lambda f: int(f.rsplit("-",1)[1].split(".")[0])):
    try: d=json.load(open(f)); snaps.append(d.get("result",d))
    except Exception: pass
def answered(b):   # the user's words are a row of the history and an assistant row follows it
    h=b["pipeline"]["history"]
    for i,m in enumerate(h):
        if m["role"]=="user" and "how are you doing today" in m["text"].lower() and not m["text"].startswith("Situation:"):
            return any(x["role"]=="assistant" and x["text"].strip() for x in h[i+1:])
    return False
req=lambda s: (s["llm"]["remote"] or {}).get("requests",0)
def good(b): return users(b)==users(a)+1 and answered(b) and b["pipeline"]["segmentsBegun"]>=1 and req(b)>req(a) and b["llm"]["activeRoute"]=="remote" and not b["llm"]["isModelLoaded"]
hit=[b for b in snaps if good(b)]
b=(hit or snaps or [a])[-1]
segs=b["pipeline"]["segmentsBegun"]; rem=(b["llm"]["remote"] or {}).get("requests",0)
ok=bool(hit)
print(("PASS " if ok else "FAIL ")+"the reply was spoken (%d segment(s)), came from the remote server (%d request(s)), with no model loaded"%(segs,rem)); sys.exit(0 if ok else 1)
PY
c 04-unlisten toggle_listening '{}'; LISTEN=0

echo "== switching back loads the selected model again"
c 05-mode set_setting '{"key":"llm.mode","value":"localOnly"}'
await_loaded 05-back True
for _ in $(seq 1 60); do c 05-vision vision_state '{}'; [ "$(j 05-vision "r['loaded']")" = "True" ] && break; done
ck "$EV/05-vision.json" 'r["loaded"]' "the projector is loaded again with the camera on"
ck "$EV/05-back.json" 'r["llm"]["isModelLoaded"] and r["llm"]["backend"]=="local" and r["llm"]["contextSize"]>0' "local only again: the model is loaded (context $(j 05-back "r['llm']['contextSize']"))"
c 06-remove remove_file '{"path":"mind-hello.aiff"}'
ck "$EV/06-remove.json" 'r["removed"]' "the pushed utterance is removed from Documents"
c 06-outside remove_file '{"path":"../Library/x"}'
ck "$EV/06-outside.json" '"outside Documents" in json.dumps(r)' "a path outside Documents is refused"
[ $fail = 0 ] && echo "MIND PASS" || echo "MIND FAIL"
exit $fail
