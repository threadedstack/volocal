#!/usr/bin/env bash
# covers: Volocal/Memory Volocal/Pipeline/IdleWork.swift Volocal/Pipeline/VoicePipeline.swift Volocal/App/PowerMonitor.swift Volocal/Models/UnifiedModelManager.swift Volocal/Models/ModelResolver.swift Volocal/Settings/MemorySettingsView.swift Volocal/Debug/HarnessCommandsSearch.swift
# serial-audio
# T02 on-device validation (search and idle work): the search model is a required model, loaded before the chat model
# and never freed. With the network kill the app boots with it loaded, a turn runs and a search uses vectors; a normal
# boot has it loaded beside the chat model (time per text and memory recorded); seeded turns are embedded in the breaks
# while injected turns keep their first token time; a paraphrase with no shared words finds its turn in the top 3 (full
# text alone does not); an exact name comes first; the scan of 50 000 vectors takes at most 150 ms; after a memory
# warning, after the app goes to the background and after a chat model load the model is loaded (not loaded again) and
# a search uses vectors.
# Evidence -> docs/ai/evidence/T02/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/T02"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
ck2() { python3 -I - "$1" "$2" "$3" "$4" <<'PY' || fail=1
import json,sys
a=json.load(open(sys.argv[1])); a=a.get("result",a) if isinstance(a,dict) else a; b=json.load(open(sys.argv[2])); b=b.get("result",b)
ok=bool(eval(sys.argv[3]))
print(("PASS " if ok else "FAIL ")+sys.argv[4]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# until_state <name> <expr over r> <seconds>: polls idle_state until the expression holds.
until_state() {
  local n="$1" expr="$2" end=$(( $(date +%s) + $3 ))
  while :; do
    c "$n" idle_state '{}'
    python3 -I - "$EV/$n.json" "$expr" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
    [ "$(date +%s)" -ge "$end" ] && return 1
    sleep 1
  done
}
PARA='{"query":"Which of my siblings relocated to Portugal?","limit":3}'
NAME='{"query":"Okonkwo-Hale","limit":3}'

# However the run ends, the notes job is released.
RECALL0=""
restore() { c 99-hold idle_hold '{"jobs":[]}'; [ -n "$RECALL0" ] && c 99-recall set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}"; }
trap restore EXIT
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00a-settings get_settings '{}'
RECALL0="$(python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));r=d.get('result',d);print(str(r.get('memory',{}).get('autoRecall',True)).lower())" "$EV/00a-settings.json" 2>/dev/null)"
c 00-hold idle_hold '{"jobs":["notes"]}'   # no note is written during the run: the search and the first token times are the only idle work measured
c 00-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 00-erase timeline_erase '{}'

# 1. Network kill from process start: the app boots with the search model loaded, a turn runs, nothing is requested from the network.
$D terminate > /dev/null; $D launch -VolocalOffline 1 > "$EV/01-launch.log" 2>&1
c 01-ready wait_ready '{"timeout":240}' 260
c 01-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 01-llm llm_config '{"maxTokens":48}'
c 01-turn timeline_turn '{"text":"Say hello in three words."}' 90
c 01-state state '{}'
c 01-idle idle_state '{}'
ck "$EV/01-turn.json" 'len(r["reply"].strip())>0' "offline: the app boots with the search model and a turn runs"
ck2 "$EV/01-state.json" "$EV/01-idle.json" 'a["network"]["offline"] and a["network"]["blockedAttempts"]==0 and b["model"]["state"]=="ready" and b["model"]["loaded"] and b["embedder"]["loaded"]' "offline: the search model is on the phone and loaded after launch, and nothing is requested from the network (blockedAttempts=0)"
c 01-embedded embed_backlog '{"wait":true,"timeout":60}' 80
c 01-search memory_search '{"query":"hello","limit":3}'
ck "$EV/01-search.json" 'r["usedVectors"] and len(r["hits"])>=1' "offline: a search uses vectors"
c 01-erase timeline_erase '{}'

# 2. Normal boot: the model is loaded before the chat model, next to it.
$D terminate > /dev/null; $D launch > "$EV/02-launch.log" 2>&1
c 02-ready wait_ready '{"timeout":240}' 260
c 02-hold idle_hold '{"jobs":["notes"]}'   # the relaunch cleared the hold
c 02-isolate mic_isolate '{"on":true}'   # this check is not about acoustics: the room stays out of it
c 02-llm llm_config '{"maxTokens":48}'
c 02-loaded idle_state '{}'
ck "$EV/02-loaded.json" 'r["model"]["state"]=="ready" and r["embedder"]["loaded"] and r["idle"]["maxConcurrent"]<=1' "the search model is loaded after launch, next to the chat model"
c 02-probe embed_probe '{"texts":["My sister moved to Lisbon last spring.","One of my siblings relocated to Portugal.","The tax return is due on Friday.","We planned a road trip along the coast.","I forgot the key to the bike shed.","The marathon is three weeks away."]}' 60
ck "$EV/02-probe.json" 'r["dims"]==384 and all(abs(n-1)<1e-3 for n in r["norms"]) and r["cosines"][1]>r["cosines"][2]+0.1 and r["meanMs"]>0 and r["embedder"]["residentMB"]>0 and r["embedder"]["threads"]==2' "384 numbers of length 1 per text; a paraphrase is closer than an unrelated sentence; time per text and loaded memory recorded"
c 02-turn timeline_turn '{"text":"Name a colour."}' 90
c 02-after idle_state '{}'
ck2 "$EV/02-turn.json" "$EV/02-after.json" 'len(a["reply"].strip())>0 and b["embedder"]["loaded"] and b["footprintMB"]<b["ceilingMB"]' "a turn runs on the chat model with the search model loaded beside it"

# 3. The planted turns, then first-token times of four turns before the backlog exists.
c 03-plant timeline_seed '{"turns":[{"role":"user","text":"My sister Maya moved to Lisbon last spring to open a bakery.","daysAgo":40},{"role":"assistant","text":"That sounds like a big step for her.","daysAgo":40},{"role":"user","text":"The dentist I see now is Dr. Okonkwo-Hale on Marsh Street.","daysAgo":12},{"role":"assistant","text":"Good to know.","daysAgo":12}]}'
# The first-token comparison is about the backlog: the same question must not match its own earlier saved copies once they are embedded, so recall is off for the run.
c 03-recall-off set_setting '{"key":"memory.autoRecall","value":false}'
Q="Say good morning to me."
c 03-reset reset_chat '{}'; c 03-prime timeline_turn "{\"text\":\"$Q\"}" 90   # one warm turn first: the four timed ones run on a warmed model
for i in 0 1 2 3; do c 03-reset reset_chat '{}'; c "03-before-$i" timeline_turn "{\"text\":\"$Q\"}" 90; done
until_state 03-drained 'r["backlog"]==0' 60

# 4. Turns to embed (6000: at about 6 ms a text on this phone, 500 are done before the second turn starts): the same
# four turns run while the backlog is worked off in the breaks.
c 04-seed embed_backlog '{"seed":6000}'
until_state 04-started "r[\"vectors\"]>$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("result",d)["vectors"])' "$EV/04-seed.json")" 30
for i in 0 1 2 3; do c 04-reset reset_chat '{}'; c "04-during-$i" timeline_turn "{\"text\":\"$Q\"}" 90; [ $i = 0 ] && c 04-mid idle_state '{}'; done
c 04-wait embed_backlog '{"wait":true,"timeout":150}' 160
ck2 "$EV/04-seed.json" "$EV/04-mid.json" 'a["seeded"]==6000 and b["backlog"]>0 and b["vectors"]>a["vectors"] and b["idle"]["stops"].get("turn",0)>a["idle"]["stops"].get("turn",0)' "the backlog is worked on in the breaks around a turn, and the turn stops the running job"
ck2 "$EV/04-seed.json" "$EV/04-wait.json" 'b["backlog"]==0 and b["vectors"]>=a["vectors"]+6000 and b["idle"]["maxConcurrent"]==1 and b["job"]["failed"]==0 and b["idle"]["stops"].get("reset",0)>a["idle"]["stops"].get("reset",0)' "all 6000 turns are embedded, one job at a time; Reset chat stopped the running job too"
python3 -I - "$EV" <<'PY' || fail=1
import json,sys,statistics
ev=sys.argv[1]
def arm(a):
    out=[]
    for i in range(4):
        d=json.load(open(f"{ev}/{a}-{i}.json")); out.append(round(d.get("result",d)["firstTokenMs"],1))
    return out
try:
    before,during=arm("03-before"),arm("04-during")
except Exception as e:
    print(f"FAIL first token comparison: {e!r}"); sys.exit(1)
worst=max(d-b for b,d in zip(before,during))
p=json.load(open(f"{ev}/02-probe.json")); p=p.get("result",p)
json.dump({"beforeMs":before,"duringMs":during,"worstDeltaMs":round(worst,1),"medianBeforeMs":statistics.median(before),"medianDuringMs":statistics.median(during),
           "embedMsPerText":round(p["meanMs"],1),"embedderResidentMB":p["embedder"]["residentMB"],"embedderLoadMs":round(p["embedder"]["loadMs"],1)},open(f"{ev}/04-summary.json","w"),indent=1)
ok=worst<=150
print(("PASS " if ok else "FAIL ")+f"first token with the backlog running: each turn within 150 ms of the same turn before (worst {worst:+.0f} ms; before {before}, during {during})"); sys.exit(0 if ok else 1)
PY

# 5. Search: meaning finds the paraphrase, full text alone does not; an exact name comes first.
c 05-para memory_search "$PARA"
c 05-para-text memory_search '{"query":"Which of my siblings relocated to Portugal?","limit":3,"mode":"text"}'
c 05-name memory_search "$NAME"
ck "$EV/05-para.json" 'r["usedVectors"] and any("Lisbon" in h["text"] for h in r["hits"])' "a paraphrase with no shared words finds the planted turn in the top 3"
ck "$EV/05-para-text.json" 'not any("Lisbon" in h["text"] for h in r["hits"])' "full text alone does not find it"
ck "$EV/05-name.json" '"Okonkwo-Hale" in r["hits"][0]["text"] and r["hits"][0].get("textRank")==1 and r["hits"][0]["neighbour"]["text"]=="Good to know."' "an exact name finds its turn first, with the turn next to it"

c 05-stored embed_probe '{"texts":["A stored text embedded right after a query."]}' 60
ck "$EV/05-stored.json" 'r.get("dims")==384 and "error" not in r' "a stored text is embedded right after a query"

# 6. 50 000 more vectors: the scan is timed three times.
c 06-seed embed_backlog '{"vectors":50000}' 300
c 06-state-before state '{}'   # evidence: the phone's thermal state and memory footprint around the scan
for i in 1 2 3; do c "06-scan-$i" memory_search "$PARA"; done
c 06-state-after state '{}'
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]; rs=[]
for i in (1,2,3):
    d=json.load(open(f"{ev}/06-scan-{i}.json")); rs.append(d.get("result",d))
scan=[round(r["scanMs"],1) for r in rs]; total=[round(r["totalMs"],1) for r in rs]
json.dump({"vectorsScanned":[r["vectorsScanned"] for r in rs],"scanMs":scan,"embedMs":[round(r["embedMs"],1) for r in rs],"totalMs":total},open(f"{ev}/06-summary.json","w"),indent=1)
ok=all(r["vectorsScanned"]>=50000 for r in rs) and max(scan)<=150 and all(any("Lisbon" in h["text"] for h in r["hits"]) for r in rs)
print(("PASS " if ok else "FAIL ")+f"scan of {rs[0]['vectorsScanned']} vectors: {scan} ms, each <= 150 ms; the planted turn is still in the top 3 (whole search {total} ms)"); sys.exit(0 if ok else 1)
PY

# 7. Memory warning: the model stays loaded (it is never freed) and a search uses vectors at once.
c 07-before idle_state '{}'
c 07-warn embed_model '{"action":"memoryWarning"}'
ck2 "$EV/07-before.json" "$EV/07-warn.json" 'b["embedder"]["loaded"] and b["model"]["loaded"] and b["embedder"]["loadMs"]==a["embedder"]["loadMs"]' "a memory warning leaves the search model loaded (not freed, not loaded again)"
c 07-name memory_search "$NAME"
c 07-para memory_search "$PARA"
ck "$EV/07-name.json" 'r["usedVectors"] and "Okonkwo-Hale" in r["hits"][0]["text"]' "right after it a search uses vectors and an exact name comes first"
ck "$EV/07-para.json" 'r["usedVectors"] and any("Lisbon" in h["text"] for h in r["hits"])' "and meaning still finds the paraphrase"

# The search model's memory and speed with the chat model loaded beside it (the figures of the plan's section 5).
python3 -I - "$EV" <<'PY' || fail=1
import json,sys
ev=sys.argv[1]
def r(n):
    d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
try:
    probe,after=r("02-probe"),r("02-after")
    q=[round(r(n)["embedMs"],1) for n in ("05-para","05-name","07-name","07-para")]
    out={"residentMBAtLoad":probe["embedder"]["residentMB"],"loadMs":round(probe["embedder"]["loadMs"],1),"queryEmbedMs":q,
         "storedTextEmbedMs":round(probe["meanMs"],1),"footprintMBWithBothLoaded":after["footprintMB"],"ceilingMB":after["ceilingMB"]}
except Exception as e:
    print(f"FAIL memory and speed record: {e!r}"); sys.exit(1)
json.dump(out,open(f"{ev}/memory-speed.json","w"),indent=1)
ok=out["residentMBAtLoad"]>0 and all(0<m<500 for m in q)
print(("PASS " if ok else "FAIL ")+f"recorded with the chat model loaded: the model adds {out['residentMBAtLoad']} MB at load; a query embeds in {q} ms"); sys.exit(0 if ok else 1)
PY

# 8. Low Power Mode pauses idle work; it resumes with its progress.
c 08-seed embed_backlog '{"seed":400}'
c 08-low set_low_power '{"on":true}'
c 08-paused idle_state '{}'
sleep 2
c 08-paused2 idle_state '{}'
ck "$EV/08-paused.json" 'r["idle"]["paused"] and r["idle"]["running"] is None and r["backlog"]>0' "Low Power Mode pauses the running job with work left"
ck2 "$EV/08-paused.json" "$EV/08-paused2.json" 'a["vectors"]==b["vectors"] and a["backlog"]==b["backlog"]' "nothing is embedded while it is on"
# The newest user turn gets its vector at query time, not in a break (idle work is still paused).
c 08-newest timeline_seed '{"turns":[{"role":"user","text":"Where did I leave my green umbrella yesterday?"}],"reset":false}'
python3 -I - "$EV/08-newest.json" > "$EV/08-args.txt" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps({"query":"Where did I leave my green umbrella yesterday?","limit":3,"newestSeq":r["lastSeq"]}))
PY
c 08-query memory_search "$(cat "$EV/08-args.txt")"
until_state 08-written "r[\"vectors\"]==$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("result",d)["vectors"]+1)' "$EV/08-paused2.json")" 20
ck2 "$EV/08-paused2.json" "$EV/08-written.json" 'b["vectors"]==a["vectors"]+1 and b["idle"]["paused"] and b["backlog"]==a["backlog"]' "the newest user turn gets its vector at query time while idle work is paused"
c 08-normal set_low_power '{"on":null}'
c 08-wait embed_backlog '{"wait":true,"timeout":120}' 140
ck "$EV/08-wait.json" 'r["backlog"]==0 and not r["idle"]["paused"]' "it resumes with its progress when Low Power Mode ends"

# 8b. The other stop triggers, each through the real pipeline while the embedding job runs.
running() { until_state "$1" 'r["idle"]["running"] is not None' 40; }
c 08c-seed embed_backlog '{"seed":20000}'
# The playback and barge-in step comes first, while the phone is coolest: a short story leaves a playback tail after its first sentence is synthesised.
$D put "$(scripts/make-utterance.sh "What colour is the sky on a clear day" --gap-ms 300 --out build/utterances/t02-sky.aiff)" Documents/t02-sky.aiff > /dev/null
$D put "$(scripts/make-utterance.sh "Stop wait tell me about the moon" --gap-ms 300 --out build/utterances/t02-stop.aiff)" Documents/t02-stop.aiff > /dev/null
# a long reply is synthesised and still playing: the job runs under it, and a confirmed barge-in stops it
STORY="The keeper climbed the stairs of the lighthouse as the wind began to rise. Far out at sea a dark line of cloud was moving toward the shore. He trimmed the lamp and watched the first rain strike the glass."
c 08c-listen listen_wait '{"timeout":30}'   # the speech input is up before the reply plays
c 08c-reply inject_assistant "$(python3 -I -c 'import json,sys; print(json.dumps({"text":sys.argv[1]}))' "$STORY")"
# The interrupt is injected as soon as the reply is playing with the job running; the state at that moment is the sample.
c 08c-interrupt inject_audio_during_job '{"path":"t02-stop.aiff","timeout":90}' 120
python3 -I - "$EV" <<'PY' || { echo "FAIL no job ran while the synthesised reply was playing"; fail=1; }
import json,sys
ev=sys.argv[1]
d=json.load(open(f"{ev}/08c-interrupt.json")); r=d.get("result",d)
a=r["atInject"]; json.dump({"result":a},open(f"{ev}/08c-barge0.json","w"))
sys.exit(0 if a["playing"] and a["idle"]["running"] is not None else 1)
PY
sleep 3
c 08c-barge1 idle_state '{}'
ck2 "$EV/08c-barge0.json" "$EV/08c-barge1.json" 'a["playing"] and a["idle"]["running"] is not None and b["idle"]["stops"].get("barge-in",0)>a["idle"]["stops"].get("barge-in",0) and b["idle"]["stops"].get("speech",0)==a["idle"]["stops"].get("speech",0)' "a confirmed barge-in stops the job that ran during playback"
c 08c-quiet wait_turn '{"timeout":60}' 70
# a chat model load (a configuration change): the job stops, the search model stays loaded
running 08c-config0
c 08c-reload llm_swap '{"models":["default"]}' 240
c 08c-config1 idle_state '{}'
c 08c-llm0 llm_config '{"maxTokens":300}'
ck2 "$EV/08c-config0.json" "$EV/08c-config1.json" 'b["idle"]["stops"].get("configuration",0)>a["idle"]["stops"].get("configuration",0) and a["embedder"]["loaded"] and b["embedder"]["loaded"] and b["embedder"]["loadMs"]==a["embedder"]["loadMs"]' "a chat model load stops the running job; the search model stays loaded (not freed, not loaded again)"
c 08c-config-search memory_search "$PARA"
ck "$EV/08c-config-search.json" 'r["usedVectors"] and any("Lisbon" in h["text"] for h in r["hits"])' "after a chat model load a search uses vectors"
# the tap
running 08c-input0
c 08c-tap toggle_listening '{}'
c 08c-input1 idle_state '{}'
grep -q listening "$EV/08c-tap.json" || c 08c-tap2 toggle_listening '{}'   # left listening, so the injected speech below is not a tap
ck2 "$EV/08c-input0.json" "$EV/08c-input1.json" 'b["idle"]["stops"].get("input",0)>a["idle"]["stops"].get("input",0)' "a tap stops the running job"
# speech starts while nothing plays
running 08c-speech0
c 08c-say inject_audio '{"path":"t02-sky.aiff"}' 60
c 08c-burst wait_burst '{"timeout":60,"minBurstMs":1300}' 70
c 08c-speech1 idle_state '{}'
ck2 "$EV/08c-speech0.json" "$EV/08c-speech1.json" 'b["idle"]["stops"].get("speech",0)>a["idle"]["stops"].get("speech",0)' "speech that starts while nothing plays stops the running job"
c 08c-quiet0 wait_turn '{"timeout":90}' 100
c 08c-llm llm_config '{"maxTokens":48}'
# the app leaves the foreground: the job stops and the search model stays loaded; back in front the work goes on
c 08c-seed2 embed_backlog '{"seed":5000}'
running 08c-bg0
xcrun devicectl device process launch --device "$DEV" --quiet com.apple.Preferences >/dev/null 2>&1 || { echo "FAIL could not background the app"; fail=1; }
sleep 4
xcrun devicectl device process launch --device "$DEV" --quiet com.threadedstack.volocal >/dev/null 2>&1 || { echo "FAIL could not foreground the app"; fail=1; }
until_state 08c-bg1 'r["embedder"]["loaded"] and r["idle"]["running"] is not None' 60
ck2 "$EV/08c-bg0.json" "$EV/08c-bg1.json" 'b["idle"]["stops"].get("inactive",0)>a["idle"]["stops"].get("inactive",0) and a["embedder"]["loaded"] and b["embedder"]["loadMs"]==a["embedder"]["loadMs"] and b["vectors"]>a["vectors"]' "leaving the foreground stops the job; the search model stays loaded (not freed, not loaded again) and the work goes on"
c 08c-bg-search memory_search "$PARA"
ck "$EV/08c-bg-search.json" 'r["usedVectors"] and any("Lisbon" in h["text"] for h in r["hits"])' "after the background a search uses vectors"

c 09-erase timeline_erase '{}'
c 09-state timeline_state '{}'
ck "$EV/09-state.json" 'all(v==0 for v in r["tables"].values())' "the run's rows and vectors are erased"
restore; trap - EXIT
[ $fail = 0 ] && echo "T02 PASS" || echo "T02 FAIL"
exit $fail
