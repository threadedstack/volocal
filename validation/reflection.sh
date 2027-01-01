#!/usr/bin/env bash
# Reflection step on-device validation (perception mode, spec section K). With the phone in perception mode against the Mac server, one seeded exchange
# and one known fact, `perception_reflect` sends exactly one plain request: the system message is the frozen reflection prompt, the user message
# begins `Now:` and carries the memory block, `Current agenda:` and `Since the last planning step:` with the seeded lines. A parsed answer replaces
# the agenda, sets the last reflection and moves the read point; an answer that does not parse changes nothing and is reported. Only the mechanics
# are asserted, never the model's words.
# covers: Volocal/Perception/ReflectionJob.swift Volocal/Perception/PerceptionPrompt.swift Volocal/Perception/PerceptionStore.swift Volocal/Debug/HarnessCommandsPerception.swift
# covers: Volocal/LLM/NoteWriters.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Memory/TimelineMemory.swift VolocalTests/Resources/reflection-prompt.txt
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac server (scripts/mac-llm-server.sh) on the tailnet.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/Reflection"; mkdir -p "$EV"
D=scripts/device.sh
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
URL="http://100.119.72.125:8080/v1"
curl -s -m 5 "$URL/models" >/dev/null || { echo "FAIL the Mac server is not reachable at $URL"; exit 1; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":300}' 320
ck "$EV/00-ready.json" 'r["ready"]' "the app is ready after launch"
c settings0 get_settings
c remote0 set_remote '{}'
PARSED="$(python3 -I - "$EV/settings0.json" "$EV/remote0.json" <<'PY'
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
st,rm=s(sys.argv[1]),s(sys.argv[2])
print("MODE0=%s URL0=%s MODEL0=%s TO0=%s" % (st["llm"]["mode"], rm["baseURL"], rm["modelName"], rm["timeoutSeconds"]))
PY
)" || { echo "FAIL cannot read the settings to put back: nothing was changed"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  if [ "$SAVED" = 1 ]; then
    $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_remote "{\"baseURL\":\"$URL0\",\"modelName\":\"$MODEL0\",\"timeoutSeconds\":$TO0}" >/dev/null 2>&1
    $D cmd timeline_erase >/dev/null 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1

# 1. Perception mode against the Mac server; a clean timeline holding one exchange and one fact (seeded rows: no model speaks, no audio).
c 01-remote set_remote "{\"baseURL\":\"$URL\",\"modelName\":\"local\",\"timeoutSeconds\":120}"
$D cmd set_setting '{"key":"llm.mode","value":"perception"}' >/dev/null
$D cmd timeline_erase >/dev/null
c 01-seed timeline_seed '{"reset":false,"turns":[{"role":"user","text":"My sister Marta is visiting on Friday and I want to cook her lasagna."},{"role":"assistant","text":"That sounds lovely, I hope the lasagna turns out well."}],"facts":[{"text":"Lance is vegetarian","turn":0}]}'
ck "$EV/01-seed.json" 'r["ok"] and r["rows"]==2 and r["facts"]==1' "one exchange and one fact are in the timeline"
c 02-state0 state '{}'
ck "$EV/02-state0.json" 'r["perception"]["reflection"]["lastReflection"] is None and r["perception"]["reflection"]["runs"]==0 and r["perception"]["reflection"]["agenda"]==[]' "no reflection has run yet and the agenda is empty"

# 2. One reflection: the request.
c 03-reflect perception_reflect '{}' 200
ck "$EV/03-reflect.json" 'r["sent"]' "one request was sent (problem: $(j 03-reflect 'r["problem"]'))"
python3 -I - "$EV/03-reflect.json" "VolocalTests/Resources/reflection-prompt.txt" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); frozen=open(sys.argv[2]).read()
u=r["user"] or ""
checks=[("the system message is exactly the frozen reflection prompt", r["system"]==frozen),
 ("the user message begins `Now:`", u.startswith("Now:")),
 ("it has the memory block with the known fact", "Known facts:\n- Lance is vegetarian" in u),
 ("it has `Current agenda:` with none (nothing was planned yet)", "Current agenda:\nnone\n" in u),
 ("it has `Since the last planning step:` with the seeded user line", "Since the last planning step:\n" in u and "User: My sister Marta is visiting on Friday and I want to cook her lasagna." in u),
 ("it has the seeded assistant line after it", "Assistant: That sounds lovely, I hope the lasagna turns out well." in u.split("Since the last planning step:")[-1]),
 ("nothing was cut", r["dropped"]==0)]
bad=0
for n,ok in checks:
    print(("PASS " if ok else "FAIL ")+n); bad+= (not ok)
sys.exit(1 if bad else 0)
PY
[ $? = 0 ] || fail=1

# 3. The answer: a parsed one replaces the agenda and sets the read point; one that does not parse changes nothing.
c 04-state1 state '{}'
PARSEDOK="$(j 03-reflect 'r["parsed"]')"
if [ "$PARSEDOK" = True ]; then
  echo "== the answer parsed"
  ck "$EV/04-state1.json" 'r["perception"]["reflection"]["lastReflection"] is not None and r["perception"]["reflection"]["runs"]==1' "the last reflection is set"
  python3 -I - "$EV/03-reflect.json" "$EV/04-state1.json" <<'PY' || fail=1
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
r,st=s(sys.argv[1]),s(sys.argv[2])
agenda=st["perception"]["reflection"]["agenda"]
ok=[(i["what"],i["when"]) for i in r["intentions"]]==[(a["what"],a["when"]) for a in agenda]
print(("PASS " if ok else "FAIL ")+"the agenda is the parsed intentions (%d)"%len(agenda))
saved=r["facts"]; ok2=set(saved)<=set(r["factsAnswered"]) and "Lance is vegetarian" not in saved
print(("PASS " if ok2 else "FAIL ")+"the facts saved are new ones from the answer (%d of %d)"%(len(saved),len(r["factsAnswered"])))
sys.exit(0 if ok and ok2 else 1)
PY
  c 05-reflect2 perception_reflect '{}' 200
  ck "$EV/05-reflect2.json" 'r["sent"] and "Since the last planning step:\nnone" in r["user"]' "a second reflection starts after the first: the seeded lines are no longer since the last planning step"
  python3 -I - "$EV/03-reflect.json" "$EV/05-reflect2.json" <<'PY' || fail=1
import json,sys
s=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
a,b=s(sys.argv[1]),s(sys.argv[2])
sec=b["user"].split("Current agenda:\n")[1].split("\nSince the last planning step:")[0]
ok=all(i["what"] in sec and i["when"] in sec for i in a["intentions"]) if a["intentions"] else sec=="none"
print(("PASS " if ok else "FAIL ")+"the second request's agenda section holds the first answer's intentions"); sys.exit(0 if ok else 1)
PY
else
  echo "== the answer did not parse"
  ck "$EV/03-reflect.json" 'not r["parsed"] and r["problem"] and r["intentions"]==[] and r["facts"]==[]' "the step reports that it did not parse: $(j 03-reflect 'r["problem"]')"
  ck "$EV/04-state1.json" 'r["perception"]["reflection"]["lastReflection"] is None and r["perception"]["reflection"]["agenda"]==[]' "nothing changed: no last reflection, no agenda"
  ck "$EV/04-state1.json" 'r["perception"]["reflection"]["last"]["parsed"] is False and r["perception"]["reflection"]["last"]["problem"]' "the state shows the last result as not parsed"
  c 05-reflect2 perception_reflect '{}' 200
  ck "$EV/05-reflect2.json" 'r["sent"] and "User: My sister Marta" in r["user"]' "the next reflection still has the seeded lines (the read point did not move)"
fi

# 4. Not in perception mode: nothing is sent.
$D cmd set_setting '{"key":"llm.mode","value":"remoteOnly"}' >/dev/null
c 06-off perception_reflect '{}'
ck "$EV/06-off.json" 'not r["sent"] and r["problem"]' "outside perception mode no request is sent: $(j 06-off 'r["problem"]')"
[ $fail = 0 ] && echo "REFLECTION PASS" || echo "REFLECTION FAIL"
exit $fail
