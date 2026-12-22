#!/usr/bin/env bash
# F08 on the real app (iPhone, Perf build, models loaded): locking to landscape turns the running app without
# disturbing the pipeline or the conversation, and the face draws in landscape as cheaply as in portrait
# (allocations per frame within f04's bound, render rate within 5% of portrait's).
# covers: Volocal/Face Volocal/App/OrientationController.swift Volocal/App/FaceHomeView.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/F08/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/F08"; mkdir -p "$EV"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$EV" "$1" "$2" <<'PY' || fail=1
import json,sys
ev,expr,label=sys.argv[1:4]
def J(n):
    d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
try: ok=bool(eval(expr))
except Exception as x: ok=False; label+=f" ({type(x).__name__}: {x})"
print(("PASS " if ok else "FAIL ")+label); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
lock() { $D cmd set_setting "{\"key\":\"face.orientation\",\"value\":\"$1\"}" </dev/null >/dev/null 2>&1; }

CONFIG=Perf $D deploy > "$EV/p-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
restore() { lock auto; $D cmd rotate '{"to":"portrait"}' >/dev/null 2>&1; }
trap restore EXIT
c p00-ready wait_ready '{"timeout":240}' 260
lock auto; c p01-port rotate '{"to":"portrait"}'
st p01-state; c p01-hist wait_history '{"count":0,"timeout":3}'
ck 'J("p01-state")["ui"]["orientation"]=="portrait" and isinstance(J("p01-hist"),list)' "baseline: the real app is in portrait and its conversation can be read"
c p02-fps-portrait fps '{"seconds":6}' 60

lock landscape; c p03-turn await_orientation '{"to":"landscape","timeoutMs":5000}'
st p03-state; c p03-hist wait_history '{"count":0,"timeout":3}'
ck 'J("p03-state")["ui"]["orientation"]=="landscape" and J("p03-state")["ui"]["size"][0]>J("p03-state")["ui"]["size"][1]' "the real app turns to landscape"
ck 'J("p03-state")["pipeline"]["state"]==J("p01-state")["pipeline"]["state"] and J("p03-state")["pipeline"]["isReady"]==True and isinstance(J("p03-hist"),list) and isinstance(J("p01-hist"),list) and len(J("p03-hist"))==len(J("p01-hist")) and J("p03-state")["ui"]["screen"]=="face" and J("p03-state")["ui"]["drawerVisible"]==False' "turning leaves the pipeline, the conversation and the face screen as they were"
$D shot F08-app-landscape >/dev/null && cp build/evidence/F08-app-landscape.png "$EV/F08-app-landscape.png" || { echo "FAIL shot"; fail=1; }
c p04-fps-landscape fps '{"seconds":6}' 60
ck 'J("p04-fps-landscape")["allocsPerFrame"]<=J("p04-fps-landscape")["baselineAllocsPerFrame"]+50' "landscape face: allocations per frame within baseline+50"
ck 'J("p04-fps-landscape")["renderHz"]>=0.95*J("p02-fps-portrait")["renderHz"]' "landscape face: render rate within 5% of portrait"
python3 -I -c "
import json
for n in ('p02-fps-portrait','p04-fps-landscape'):
    r=json.load(open('$EV/'+n+'.json'))['result']; print(n, {k:r.get(k) for k in ('renderHz','p95FrameMs','allocsPerFrame','baselineAllocsPerFrame')})"

lock auto; c p05-port rotate '{"to":"portrait"}'; st p05-state
ck 'J("p05-state")["ui"]["orientation"]=="portrait" and J("p05-state")["ui"]["orientationLock"]=="auto"' "restored: Auto, portrait"
exit $fail
