#!/usr/bin/env bash
# C04 (context plan 4.2 to 4.4) on the remote path: the compaction criteria of validation/c04.sh with the window the Mac's llama-server reports (`/props`),
# the note request going to the remote model and, when it fails, to the local model.
#   a name, a number and a preference are planted; the notes are written by the remote model (the job records its route); the history is then seeded past
#     the window and the name is asked: the reply uses it, and the request the server received carries it once, in the system message's memory block,
#     and in no other message; with Auto-compact off the request has no memory block and the reply does not know the colour;
#   every reply carries a mood tag; the request bytes before the cut stay the same from turn to turn between steps (the server's prefix cache holds) and the
#     step moves every covered exchange at once (`compact_now`: the request after it starts at the first exchange no note covers);
#   with the remote endpoint failing, the note job's next job is written by the local model (route `local`) and the turn is still answered.
# covers: Volocal/LLM/CompactionJob.swift Volocal/LLM/NoteWriters.swift Volocal/LLM/RemoteHistoryCut.swift Volocal/LLM/RemoteOpenAIProvider.swift Volocal/LLM/LLMManager.swift
# covers: Volocal/LLM/ContextAssembler.swift Volocal/LLM/LocalLlamaProvider+Memory.swift Volocal/LLM/PromptFitter.swift Volocal/Memory/MemoryBlock.swift Volocal/Memory/MemoryContext.swift
# covers: Volocal/Memory/TimelineMemory.swift Volocal/Pipeline/NoteJob.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Pipeline/VoicePipeline+MemoryTool.swift Volocal/Debug/HarnessCommandsCompact.swift scripts/mac-llm-server.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the Mac's llama-server on the tailnet. Evidence -> docs/ai/evidence/C04/remote-*.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/C04"; mkdir -p "$EV"
D=scripts/device.sh
BASE=http://100.119.72.125:8080
fail=0
. scripts/c01-lib.sh
c() { local n="$1"; shift; $D cmd "$@" > "$EV/remote-$n.json" 2>&1; }
ckr() { ck "$EV/remote-$1.json" "$2" "$3"; }
jr() { python3 -I - "$EV/remote-$1.json" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
print(json.dumps(eval(sys.argv[2])))
PY
}
turn() { c "$1" timeline_turn "{\"text\":\"$2\",\"timeout\":120}" 140; }
scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start
curl -sf "$BASE/v1/models" >/dev/null || { echo "FAIL the Mac's llama-server does not answer"; exit 1; }
# The build (and its bundled C01 calibration) is installed by c01@0-install; this check fails unless the phone still runs it.
. scripts/c01-install-check.sh
c01_require_install 
$D cmd wait_ready '{"timeout":240}' 260 > /dev/null 2>&1
c settings0 get_settings
PARSED="$(python3 -I - "$EV/remote-settings0.json" <<'PY'
import json,sys
st=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
f=st["activeModelID"]
print("MODE0=%s CAM0=%s RECALL0=%s MODEL0=%s AUTO0=%s" % (st["llm"]["mode"], st["camera"]["mode"], "true" if st["memory"]["autoRecall"] else "false", f,
      "false" if st.get("autoCompactOffByModelID",{}).get(f) else "true"))
print("REMOTE0='%s'" % json.dumps(st["llm"]["remote"]))
PY
)" || { echo "FAIL cannot read the settings to put back"; exit 1; }
SAVED=0; eval "$PARSED"
restore() {
  local rc=$?
  $D cmd reset_chat >/dev/null 2>&1
  if [ "$SAVED" = 1 ]; then
    $D cmd set_remote "$REMOTE0" >/dev/null 2>&1; $D cmd set_llm_mode "{\"mode\":\"$MODE0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"memory.autoRecall\",\"value\":$RECALL0}" >/dev/null 2>&1
    $D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":$AUTO0}" >/dev/null 2>&1
  fi
  exit $rc
}
trap restore EXIT
SAVED=1
$D cmd set_remote "{\"baseURL\":\"$BASE/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remoteOnly"}' >/dev/null
$D cmd set_setting '{"key":"camera.mode","value":"off"}' >/dev/null
$D cmd set_setting '{"key":"memory.autoRecall","value":false}' >/dev/null
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null
$D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
c win0 budget_state '{"refresh":true}'
N="$(jr win0 'r["n"]')"
ckr win0 'r["path"]=="remote" and r["windowSource"]=="server"' "the remote window is the one the server reports ($N)"

# 1. The planted exchanges, and their notes written by the remote model.
turn p1 "My name is Dana and I live in Lisbon."
turn p2 "My locker number is 4417, please remember it."
turn p3 "My favourite colour is green."
c ts0 timeline_state; LAST="$(jr ts0 'r["nextSeq"]-1')"
for _ in $(seq 1 30); do
  $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
  c ms0 memory_state
  python3 -I - "$EV/remote-ms0.json" "$LAST" <<'PY' && break
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
sys.exit(0 if r["coveredThrough"]>=int(sys.argv[2])-2 else 1)
PY
done
# The job log lives as long as the app: only this run's jobs (rows from the first planted turn on) say who wrote this run's notes.
RUNJ='[x for x in r["noteJob"]["jobs"] if x["first"]>=r["firstMessageSeq"]]'
ckr ms0 'r["notes"]>=1 and r["facts"]>=1 and all(x["route"]=="remote" for x in '"$RUNJ"' if x.get("accepted"))' "the notes were written by the remote model ($(jr ms0 'r["notes"]') notes, $(jr ms0 'r["facts"]') fact lines; rejections this run $(jr ms0 'sum(1 for x in '"$RUNJ"' if not x.get("accepted"))'))"
c rows timeline_rows '{"last":6}'
ckr rows 'all(x.get("raw","").lstrip().startswith("[mood:") for x in r["rows"] if x["role"]=="assistant")' "the mood tag is produced on every reply (raw reply rows)"

# 2. The history is seeded past the window: the request is cut, the memory block carries the planted facts.
EXCH="$(python3 -I - "$EV/remote-win0.json" <<'PY'
import json,sys
r=(lambda d:d.get("result",d))(json.load(open(sys.argv[1])))
print(r["H"]//(2*60)+2)
PY
)"
# The seeded exchanges come with short notes (`notes`): a block whose notes compress leaves the window room for the turns between steps.
# The filler is about the weather and holds none of the words a question about the planted facts would use (name, address, user, history).
PAIRS="$(python3 -I - "$EXCH" <<'PY'
import json,sys
n=int(sys.argv[1])*2; body="clouds drifted slowly over the hills while a cool wind moved through the valley and the evening light faded to a soft grey over the water below the old bridge"
print(json.dumps([[f"Weather report number {i}: {body}.",f"Sky report number {i}: {body}, and the first stars came out."] for i in range(n)]))
PY
)"
c seed bg_seed "{\"pairs\":$PAIRS,\"notes\":true}"
turn q1 "What is my name and where do I live?"
c b1 last_remote_body '{}'
c ms1 memory_state '{"find":"Dana"}'
BEFORE="$(jr ms1 'r["remote"]["firstVerbatimSeq"]')"
python3 -I - "$EV/remote-q1.json" "$EV/remote-b1.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
q,b=ld(sys.argv[1]),ld(sys.argv[2])
body=json.loads(b["body"]); msgs=body["messages"]
sysmsg=msgs[0]["content"]; # A tool result may carry rows a note in the block covers (the note is a summary): the rows the request carries verbatim are the live window's messages.
others=[m["content"] if isinstance(m["content"],str) else json.dumps(m["content"]) for m in msgs[1:] if m.get("role")!="tool"]
ok=True
def gate(n,c,d=""):
    global ok; ok&=bool(c); print(("PASS " if c else "FAIL ")+n+(" "+d if d else ""))
gate("the reply uses the name","dana" in q["reply"].lower())
gate("the request's system message carries the memory block before the mood instruction","Earlier:" in sysmsg and sysmsg.index("Earlier:")<sysmsg.rindex("[mood:") and "Dana" in sysmsg)
gate("the name is in no other message of the request (nothing is in the prompt twice)",sum(m.count("Dana") for m in others if "What is my name" not in m)==0)
sys.exit(0 if ok else 1)
PY

# 3. A step moves every covered exchange at once; the bytes before the cut stay the same between steps.
# The step is started with every note it needs written (the seeded exchanges carry short notes): the window then has room, so the
# turns between steps are not cut by the window and only a step moves the start (4.4).
turn q2 "Say one small thing about the number one, in one short sentence."   # the window holds two exchanges: a step needs both
c cn0 compact_now '{"wait":180}' 220
ckr cn0 'r.get("coveredThrough",-1)>=r.get("needed",1<<60)' "the step was started with every note it needs written ($(jr cn0 'r.get("how", r.get("error"))'))"
# The setup is valid only when the step left the window room for at least three mean exchanges: the assertions below are about the bytes between steps.
# The room is the remote budget's history room `H` (the block already taken out of it), the exchange the seeded history's mean.
c ms2 memory_state; c bud1 budget_state '{}'; failed_before=$fail
python3 -I - "$EV/remote-ms2.json" "$EV/remote-bud1.json" <<'PY' || fail=1
import json,sys
ld=lambda p:(lambda d:d.get("result",d))(json.load(open(p)))
m,b=ld(sys.argv[1]),ld(sys.argv[2])
mean=b["history"]["tokens"]/max(1,b["history"]["messages"]//2); room=m["budget"]["H"]
ok=room>=3*mean
print(("PASS " if ok else "FAIL ")+"setup: after the step the window has room for three exchanges (history room %d tokens, mean exchange %.0f, memory block %s tokens)"%(room,mean,m["mem"])); sys.exit(0 if ok else 1)
PY
[ "$fail" = "$failed_before" ] || { echo "FAIL the memory block leaves no room for the turns between steps: the assertions below need a window with room"; exit 1; }
c m1 timeline_state
turn t1 "Say one small thing about the number two, in one short sentence."
c b2 last_remote_body '{}'
turn t2 "And one small thing about the number three, in one short sentence."
c b3 last_remote_body '{}'
python3 -I - "$EV/remote-b2.json" "$EV/remote-b3.json" <<'PY' || fail=1
import json,sys
ld=lambda p:json.loads((lambda d:d.get("result",d))(json.load(open(p)))["body"])["messages"]
m2,m3=ld(sys.argv[1]),ld(sys.argv[2])
common=0
while common<min(len(m2),len(m3)) and m2[common]==m3[common]: common+=1
ok=common>=len(m2)-1 and common>1
print(("PASS " if ok else "FAIL ")+"between steps the request bytes before the new exchange are identical, the system block with the memory block included (%d of %d messages equal)"%(common,len(m2)))
sys.exit(0 if ok else 1)
PY
# One more turn between steps, so the request before the step holds three exchanges and the step has something to move out.
turn tx "And one small thing about the number four, in one short sentence."
c bx last_remote_body '{}'
c cn compact_now '{"wait":180}' 220
turn t3 "And one last small thing about the number five, in one short sentence."
c b4 last_remote_body '{}'; c ms2 memory_state
ckr ms2 'r["remote"]["shown"] and r["remote"]["firstVerbatimSeq"]>int("'"$BEFORE"'")' "after the step the request starts at the first exchange no note covers (its memory block was built for row $(jr ms2 'r["remote"]["firstVerbatimSeq"]'), it was $BEFORE)"
python3 -I - "$EV/remote-bx.json" "$EV/remote-b4.json" <<'PY' || fail=1
import json,sys
ld=lambda p:json.loads((lambda d:d.get("result",d))(json.load(open(p)))["body"])["messages"]
a,b=ld(sys.argv[1]),ld(sys.argv[2])
ok=len(b)<len(a) and a[0]!=b[0]
print(("PASS " if ok else "FAIL ")+"the step changed the request's start once (system block with the new notes, fewer messages: %d then %d)"%(len(a),len(b)))
sys.exit(0 if ok else 1)
PY

# 4. Auto-compact off: no memory block in the request.
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":false}" >/dev/null
turn o1 "What is my favourite colour?"
c b5 last_remote_body '{}'
ckr o1 '"green" not in r["reply"].lower()' "with Auto-compact off the reply does not know the colour"
ckr b5 '"Earlier:" not in json.loads(r["body"])["messages"][0]["content"]' "with Auto-compact off the request carries no memory block"
$D cmd set_setting "{\"key\":\"autoCompactByModelID.$MODEL0\",\"value\":true}" >/dev/null

# 5. The remote endpoint fails: the next note is written by the local model and the turn is answered.
$D cmd set_remote "{\"baseURL\":\"http://100.119.72.125:9/v1\",\"modelName\":\"local\"}" >/dev/null
$D cmd set_llm_mode '{"mode":"remotePreferredWithLocalFallback"}' >/dev/null
turn f1 "My cat is called Biscuit."
$D cmd bg_wait '{"for":"idle","timeout":120}' 140 >/dev/null 2>&1
c ms3 memory_state
ckr f1 'len(r["reply"])>0' "with the remote endpoint failing the turn is answered (by the local model)"
ckr ms3 'any(x.get("accepted") and x["route"]=="local" for x in r["noteJob"]["jobs"])' "and a note was written by the local model after the remote request failed (failures counted: $(jr ms3 'r["noteJob"]["failures"]'))"
exit $fail
