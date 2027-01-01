#!/usr/bin/env bash
# Senses of perception mode on the iPhone: every permission is answered (the system prompts are tapped at the phone), the readings of phone, network, audio, motion,
# calendar, location and sound appear in the store, a final while the companion has not spoken since the last report lands in the overheard log and not
# in the chat, one after it spoke starts a turn, a glance returns a sentence from the Mac, and with the app in the background (Settings in front) the mic
# stays listening and a spoken line still arrives as an overheard line.
# covers: Volocal/Perception Volocal/Debug/HarnessCommandsPerception.swift Volocal/Pipeline/VoicePipeline.swift Volocal/TTS/TTSManager.swift
# covers: Volocal/STT/STTManager.swift Volocal/App/VolocalApp.swift project.yml
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER), the models on the phone and the Mac server (scripts/mac-llm-server.sh) answering on the tailnet.
# Evidence -> docs/ai/evidence/senses/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/senses"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "$EV"/*.json "$EV"/*.log
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
BUNDLE=com.threadedstack.volocal
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# Reads the perception state until PRED (python, over r) holds or the time is up; the last state stays in $EV/$1.json.
until_state() { local n="$1" pred="$2" secs="${3:-120}" t0=$SECONDS
  while :; do $D cmd perception_state > "$EV/$n.json" 2>&1
    python3 -I - "$EV/$n.json" "$pred" <<'PY' && return 0
import json,sys
try: d=json.load(open(sys.argv[1])); r=d.get("result",d)
except Exception: sys.exit(1)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
    [ $((SECONDS-t0)) -ge "$secs" ] && return 1
    sleep 2
  done; }
MAC=http://100.119.72.125:8080/v1

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c ready wait_ready '{"timeout":300}' 310
c settings0 get_settings '{}'
read -r MODE BASE MODEL CAM < <(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print(r["llm"]["mode"], r["llm"]["remote"]["baseURL"], r["llm"]["remote"]["modelName"], r["camera"]["mode"])' "$EV/settings0.json")
restore() {
  xcrun devicectl device process launch --device "$DEV" "$BUNDLE" >/dev/null 2>&1
  c r99-isolate mic_isolate '{"on":false}'
  c r99-camera camera "{\"force\":false,\"mode\":\"$CAM\"}"
  c r99-rm1 remove_file '{"path":"senses-bg.aiff"}'; c r99-rm2 remove_file '{"path":"senses-addr.aiff"}'
  c r99-mode set_llm_mode "{\"mode\":\"$MODE\"}"
  c r99-remote set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"$MODEL\"}"
  c r99-chat reset_chat '{}'
}
trap restore EXIT

c remote set_remote "{\"baseURL\":\"$MAC\",\"modelName\":\"local\"}"
c mode set_llm_mode '{"mode":"perception"}'
# Every permission of perception mode has an answer (iOS keeps it). The requests are made one at a time while the app is in front; a system prompt
# still open is answered at the phone and waited for here. A permission that is not given is a failure.
until_state access0 'not any(v["access"]=="unknown" for v in r["senses"].values()) and r["appState"]=="active"' 600
ck "$EV/access0.json" 'not any(v["access"]=="unknown" for v in r["senses"].values())' "every perception permission is answered: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print({k:v["access"] for k,v in r["senses"].items()})' "$EV/access0.json" 2>/dev/null)"
# The answers persist: after a relaunch every sense is answered again with no prompt (Focus reads `authorized` before any request).
xcrun devicectl device process launch --device "$DEV" --terminate-existing "$BUNDLE" > "$EV/relaunch.log" 2>&1
c ready2 wait_ready '{"timeout":300}' 310
until_state access1 'not any(v["access"]=="unknown" for v in r["senses"].values()) and r["appState"]=="active"' 60
ck "$EV/access1.json" 'not any(v["access"]=="unknown" for v in r["senses"].values()) and r["senses"]["focus"]["detail"].startswith("status before the request 3")' "after a relaunch every permission is answered without a prompt: focus $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print(r["senses"]["focus"])' "$EV/access1.json" 2>/dev/null)"
c camera camera '{"force":true,"mode":"onRequest","position":"front"}'
c listen-state state
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["stt"]["listening"] else 1)' "$EV/listen-state.json" || c listen toggle_listening '{}'

echo "== readings"
until_state readings '(lambda x: all(k in x for k in ("phone","network","audio","motion","calendar","location","sound")))(r["readings"])' 150
ck "$EV/readings.json" 'all(k in r["readings"] for k in ("phone","network","audio","motion","calendar","location","sound"))' "readings appear for phone, network, audio, motion, calendar, location and sound: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print({k:v["text"] for k,v in r["readings"].items()})' "$EV/readings.json" 2>/dev/null)"
ck "$EV/readings.json" 'r["readings"]["network"]["text"].endswith("Mac reachable")' "the network reading says the Mac is reachable"
ck "$EV/readings.json" 'r["running"] and r["mode"]=="perception" and all(v["access"]=="granted" for k,v in r["senses"].items() if k in ("location","calendar","motion","phone","network","audio"))' "the senses run and their permissions are granted"
ck "$EV/readings.json" 'all(r["senses"][k]["access"]=="granted" for k in ("focus","playing","photos","contacts"))' "focus, playing, photos and contacts are granted"
ck "$EV/readings.json" 'r["appState"]=="active"' "the app is in front while the readings are taken"
c isolate mic_isolate '{"on":true}'   # from here the room reaches nothing: the injected audio is the only input

echo "== overheard or addressed"
c i1 inject_transcript '{"text":"I think we should order pizza tonight."}'
c s1 state
# The live loop may have spoken since the last report (a proactive turn): the rule is judged on the times the decision was made on.
python3 -I - "$EV/s1.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); p=r["perception"]; f=p["lastFinal"]; T="I think we should order pizza tonight."
chat=any(m["role"]=="user" and m["text"].strip()==T for m in r["pipeline"]["history"])
addressed=f["spoke"] is not None and f["spoke"]>(f["report"] or 0)
ok=f["text"]==T and f["overheard"]==(not addressed) and ((chat) if addressed else (p["lastHeard"]==T and p["lastHeardSpeaker"]=="the user" and not chat))
print(("PASS" if ok else "FAIL"),"a final follows the rule (spoke since the report=%s): overheard=%s chat=%s speaker=%s"%(addressed,f["overheard"],chat,p["lastHeardSpeaker"])); sys.exit(0 if ok else 1)
PY
# The final above asked the loop for a report: the companion speaks once that report is built and answered, so no report is built after it (the rule is
# "spoke since the last report").
for _ in $(seq 1 180); do
  $D cmd state > "$EV/quiet.json" 2>&1
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); l=r["perception"]["loop"]; sys.exit(0 if not l["eventPending"] and not l["inFlight"] else 1)' "$EV/quiet.json" && break
done
ck "$EV/quiet.json" 'not r["perception"]["loop"]["eventPending"] and not r["perception"]["loop"]["inFlight"]' "the loop has no report pending or in flight before the companion speaks"
c say inject_assistant '{"text":"[happy] Sure, pizza sounds great."}'
until_state spoke 'r["addressed"]' 60
ck "$EV/spoke.json" 'r["addressed"] and r["lastSpoke"] is not None' "the companion having spoken makes the next final addressed to it"
for i in $(seq 1 30); do $D cmd state > "$EV/s2pre.json" 2>&1; python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["pipeline"]["state"]=="listening" else 1)' "$EV/s2pre.json" && break; sleep 1; done
scripts/make-utterance.sh "What toppings do you recommend" --gap-ms 300 --rate 150 --out build/utterances/senses-addr.aiff >/dev/null
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" --source build/utterances/senses-addr.aiff --destination "Documents/senses-addr.aiff" --quiet >/dev/null 2>&1
$D cmd inject_audio '{"path":"senses-addr.aiff"}' 90 > "$EV/i2.json" 2>&1
c turn wait_turn '{"timeout":120}' 130
c s2 state
ck "$EV/s2.json" 'any("topping" in m["text"].lower() for m in r["pipeline"]["history"] if m["role"]=="user") and not any("topping" in o["text"].lower() for o in r["perception"]["overheard"])' "a spoken final after the companion spoke is an ordinary turn in the chat, not overheard"
c rep perception_report '{}'
ck "$EV/rep.json" 'r["addressed"]==False' "a report built after the companion spoke ends the conversation"
c i3 inject_transcript '{"text":"Maybe we should also get some salad."}'
c s3 state
# The loop may answer the report itself (a proactive turn) around the final; the rule is judged on the times the decision was made on.
python3 -I - "$EV/s3.json" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d); f=r["perception"]["lastFinal"]
chat=any(m["role"]=="user" and m["text"].strip()=="Maybe we should also get some salad." for m in r["pipeline"]["history"]); heard=r["perception"]["lastHeard"]=="Maybe we should also get some salad."
addressed=f["spoke"] is not None and f["spoke"]>(f["report"] or 0)
ok=f["text"]=="Maybe we should also get some salad." and f["overheard"]==(not addressed) and (chat if addressed else (heard and not chat))
print(("PASS" if ok else "FAIL"),"the final after a report follows the rule (spoke since the report=%s): chat=%s overheard=%s"%(addressed,chat,heard)); sys.exit(0 if ok else 1)
PY

echo "== glance"
glance=0
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do $D cmd perception_glance '{}' 120 > "$EV/glance.json" 2>&1 && { glance=1; break; }; sleep 3; done
ck "$EV/glance.json" 'len(r.get("text",""))>15 and " " in r.get("text","")' "a camera glance returns a sentence from the Mac: $(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("result",d))' "$EV/glance.json" 2>/dev/null | cut -c1-160)"
c s4 state
ck "$EV/s4.json" 'r["perception"]["glance"] is not None and r["perception"]["glance"]["text"]==r["perception"]["glance"]["text"].strip()' "the glance is in the store"

echo "== in the background"
scripts/make-utterance.sh "We should call her tomorrow morning about the schedule" --gap-ms 300 --rate 150 --out build/utterances/senses-bg.aiff >/dev/null
xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" --source build/utterances/senses-bg.aiff --destination "Documents/senses-bg.aiff" --quiet >/dev/null 2>&1
c mic0 perception_mic '{}'
c rep2 perception_report '{}'
c s5 state
N0=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print(r["perception"]["heardCount"])' "$EV/s5.json")
xcrun devicectl device process launch --device "$DEV" com.apple.Preferences > "$EV/settings-launch.log" 2>&1
bg=0; for i in 1 2 3 4 5 6 7 8 9 10; do $D cmd perception_mic '{}' 30 > "$EV/mic1.json" 2>&1 && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["appState"]=="background" else 1)' "$EV/mic1.json" && { bg=1; break; }; sleep 2; done
ck "$EV/mic1.json" 'r["appState"]=="background" and r["listening"] and r["engineRunning"]' "with the app in the background the app still answers, the engine runs and STT listens"
c mic2 perception_mic '{}'
python3 -I - "$EV/mic1.json" "$EV/mic2.json" <<'PY' || fail=1
import json,sys
a,b=[(lambda d:d.get("result",d))(json.load(open(p))) for p in sys.argv[1:3]]
ok=b["inputCallbacks"]>a["inputCallbacks"]
print(("PASS" if ok else "FAIL"),"mic callbacks keep arriving in the background: %d -> %d"%(a["inputCallbacks"],b["inputCallbacks"])); sys.exit(0 if ok else 1)
PY
$D cmd inject_audio '{"path":"senses-bg.aiff"}' 90 > "$EV/inject-bg.json" 2>&1
until_state bgheard "'call her tomorrow' in ((r['lastFinal'] or {}).get('text','').lower()) and r['appState']=='background'" 90
ck "$EV/bgheard.json" "'call her tomorrow' in r['lastFinal']['text'].lower() and r['appState']=='background' and (r['heardCount']>$N0 if r['lastFinal']['overheard'] else True)" "speech heard while the app is in the background is recognised and handled by the rule (overheard=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); print(r["lastFinal"]["overheard"], r["lastFinal"]["text"])' "$EV/bgheard.json" 2>/dev/null))"
$D cmd tts_speak '{"text":"I am still here with the screen off."}' 90 > "$EV/tts-bg.json" 2>&1
ck "$EV/tts-bg.json" 'r["error"]=="" and r["failureCount"]==0 and r["suppressedCount"]==0 and r["inactive"]==False and r["ms"]>500' "the companion speaks with the app in the background (no speak refused, no failure)"
xcrun devicectl device process launch --device "$DEV" "$BUNDLE" > /dev/null 2>&1
until_state front0 'r["appState"]=="active"' 30
c front perception_mic '{}'
ck "$EV/front.json" 'r["appState"]=="active" and r["listening"]' "back in front the mic is still listening"
echo "== leaving perception mode"
c leave set_llm_mode '{"mode":"remoteOnly"}'
until_state left 'r["running"]==False and r["sound"]==False' 30
ck "$EV/left.json" 'r["running"]==False and r["sound"]==False' "leaving perception mode stops the senses and the sound classifier"
for i in $(seq 1 40); do c left-state state; python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["stt"]["listening"] else 1)' "$EV/left-state.json" && break; sleep 1; done
ck "$EV/left-state.json" 'r["stt"]["listening"]' "outside perception mode the mic is still listening in front"
echo "== done fail=$fail"
exit $fail
