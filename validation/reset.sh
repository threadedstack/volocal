#!/usr/bin/env bash
# covers: Volocal/Debug/HarnessCommandsReset.swift Volocal/App/SettingsStore.swift scripts/device-lock.sh
# serial-audio
# phone_reset on the iPhone: the phone is dirtied through the harness (settings, a seeded window and saved notes, maxTokens, autoRecall, camera mode,
# a persona and a rule, mic isolation, offline network, an idle hold, the look tool, face pause), `phone_reset` runs, and every one is back to what a
# clean phone reports. The clean baseline is the summary and get_settings of a first reset; the models, the selected model and the packs must be unchanged.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/reset"; mkdir -p "$EV"
D=scripts/device.sh
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
cx() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1 || { echo "FAIL $n (see $EV/$n.json)"; exit 1; }; }
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260

# Baseline: a first reset gives the state a clean phone reports.
c 01-clean phone_reset '{}' 90 || { echo "FAIL phone_reset (see $EV/01-clean.json)"; exit 1; }
c 01-clean-settings get_settings
c 01-clean-models models_state
c 01-clean-packs knowledge_packs

# Dirty it.
cx 02-persona persona_crud '{"op":"create","name":"Reset check","prompt":"Talk like a pirate."}'
python3 -I - "$EV" <<'PY' > "$EV/persona-id.txt"
import json,sys
d=json.load(open(sys.argv[1]+"/02-persona.json")); r=d.get("result",d); print((r.get("persona") or r).get("id",""))
PY
cx 02-select persona_crud "{\"op\":\"select\",\"id\":\"$(cat "$EV/persona-id.txt")\"}"
cx 02-rule rules_state '{"op":"add","text":"Always say arr."}'
cx 02-seed timeline_seed '{"turns":[{"role":"user","text":"reset check one","daysAgo":3},{"role":"assistant","text":"reset check two","daysAgo":3}],"notes":[{"from":0,"to":1,"text":"reset check note"}],"reset":false}'
cx 02-hist seed_history '{"messages":[{"role":"user","text":"reset window"},{"role":"assistant","text":"seeded reply"}]}'
cx 02-max llm_config '{"maxTokens":9}'
cx 02-recall set_setting '{"key":"memory.autoRecall","value":false}'
cx 02-wait set_setting '{"key":"memory.longestWaitSeconds","value":7}'
cx 02-camera set_setting '{"key":"camera.mode","value":"continuous"}'
cx 02-mode set_setting '{"key":"llm.mode","value":"remoteOnly"}'
cx 02-sleep set_setting '{"key":"debug.sleepScale","value":40}'
cx 02-mic mic_isolate '{"on":true}'
cx 02-net set_network '{"offline":true}'
cx 02-idle idle_hold '{"jobs":["compact"]}'
cx 02-look tool_debug '{"look":true,"echo":true}'
cx 02-face face_pause '{"on":true}'
cx 02-threshold tool_decide '{"texts":["hello"],"threshold":0.9,"lead":"Start with"}'
cx 02-dirty-settings get_settings
cx 02-rules-now rules_state '{}'
cx 02-persona-now persona_crud '{"op":"list"}'
cx 02-timeline-now timeline_state '{}'
cx 02-llm-now llm_config '{}'

# Reset.
c 03-reset phone_reset '{}' 90 || { echo "FAIL phone_reset after dirtying (see $EV/03-reset.json)"; exit 1; }
c 03-settings get_settings
c 03-models models_state
c 03-packs knowledge_packs

python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
def r(n):
    d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
fail=0
def ck(ok,what):
    global fail
    print(("PASS " if ok else "FAIL ")+what)
    if not ok: fail=1
clean,after=r("01-clean"),r("03-reset")
cs,as_,ds=r("01-clean-settings"),r("03-settings"),r("02-dirty-settings")
# The dirtying took (so the reset has something to undo).
ck(ds["memory"]["autoRecall"] is False and ds["camera"]["mode"]=="continuous" and ds["llm"]["mode"]=="remoteOnly","the settings were dirtied")
ck(r("02-llm-now")["maxTokens"]==9,"maxTokens was dirtied")
ck(r("02-rules-now")["count"]>=1 if "count" in r("02-rules-now") else len(r("02-rules-now").get("rules",[]))>=1,"a rule was added")
pd=r("02-persona-now"); ck(pd.get("count",0)>1 and pd.get("active")=="Reset check","the persona was selected")
ck(r("02-timeline-now")["turns"]>=2 and r("02-timeline-now")["notes"]>=1,"turns and a note were saved")
ck(r("02-mic")["isolated"] is True and r("02-net")["offline"] is True and r("02-idle")["held"]==["compact"] and r("02-face")["paused"] is True and "look" in r("02-look")["enabled"],"the debug toggles were set")
# Everything is back to the clean baseline.
keep={"loadedVersion","migratedFrom","saveCount"}
ck({k:v for k,v in as_.items() if k not in keep}=={k:v for k,v in cs.items() if k not in keep},"get_settings equals the clean baseline")
for k in ["memoryRows","turns","notes","summaries","facts","rules","personaName","llmMode","cameraMode","cameraPosition","autoRecall","maxTokens","history","model","toggles"]:
    ck(after.get(k)==clean.get(k),f"{k} = {after.get(k)!r} as on a clean phone")
ck(after["memoryRows"]==0 and after["turns"]==0 and after["rules"]==0 and after["history"]==0,"no saved memory, no rules, empty window")
t=after["toggles"]
ck(not t["offline"] and not t["micIsolated"] and not t["facePaused"] and t["idleHeld"]==[] and not t["savingOff"] and t["debugLead"]=="","debug toggles are off")
ck(abs(t["openerThreshold"]-after["calibratedOpenerThreshold"])<1e-9,"openerThreshold is the calibrated one (value read from the app: NativeToolCalling.calibratedThreshold)")
ck(after["dirty"]==[] and after["ok"] is True,"nothing dirty")
# What the phone is installed with stays.
def strip(x,drop):
    if isinstance(x,dict): return {k:strip(v,drop) for k,v in x.items() if k not in drop}
    if isinstance(x,list): return [strip(v,drop) for v in x]
    return x
ck(strip(r("03-models"),{"freeBytes","partialBytes"})==strip(r("01-clean-models"),{"freeBytes","partialBytes"}),"models_state unchanged (downloaded models and the selected model stay)")
ck(strip(r("03-packs"),{"freeBytes","fileBytes"})==strip(r("01-clean-packs"),{"freeBytes","fileBytes"}),"installed knowledge packs unchanged")
sys.exit(fail)
PY
