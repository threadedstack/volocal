#!/usr/bin/env bash
# CKPT: what a memory warning frees (docs/ai/initial-spec.md, Memory warning rev 3.6), proven on the iPhone with the app's real handler
# (`ckpt_warning`) at two states of the default model, projector up, camera as the user has it, after 3 spoken turns (a rolling checkpoint held):
#  (a) the settled state: nothing is shed (a few MB over the smallest settled value: only the cheapest covering set), the rolling checkpoint is kept, the next turn runs in checkpoint mode;
#  (b) the footprint put over the plan by a known amount (`ckpt_hold`: a real resident allocation, released on every path out): the shed set covers
#      it and is the cheapest set that does, and the bytes it freed are confirmed by this script's own before/after `os_proc_available_memory`
#      readings (not the app's detail arithmetic) once the system has handed them back (the hold may itself draw the system's warning; that real
#      warning is the one asserted, else the handler is run here); the rolling checkpoint is kept and the next turn runs in checkpoint mode.
# The natural warning at a full window (the c01 `+turns` run) is separate evidence (docs/ai/evidence/C01/), not re-run here.
# Usage: validation/ckpt.sh   (deploys the build like the other checks; under 600 s, no fixed sleeps)
# target: device
# covers: Volocal/LLM/WarningShedding.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/Debug/HarnessCommandsCkpt.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommandsMemory.swift Volocal/Debug/HarnessCommands.swift scripts/make-utterance.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence: docs/ai/evidence/CKPT/{warning-a,hold,warning-b,turns}.json and result.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
EV="$ROOT/docs/ai/evidence/CKPT"; mkdir -p "$EV" "$ROOT/build/utterances"
# The build is put on the phone the way the other checks do (`device.sh deploy`: builds and installs only when the sources changed). Another lane's
# install can replace it afterwards, so the harness command this check needs is probed and the built app installed again when it is missing.
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy: $(tail -3 "$EV/deploy.log")"; exit 1; }
$D cmd wait_ready '{"timeout":240}' 260 >/dev/null 2>&1
if ! $D cmd ckpt_hold '{"mb":0}' >/dev/null 2>&1; then
  $D install >> "$EV/deploy.log" 2>&1 && $D launch >> "$EV/deploy.log" 2>&1
  $D cmd wait_ready '{"timeout":240}' 260 >/dev/null 2>&1
  $D cmd ckpt_hold '{"mb":0}' >/dev/null 2>&1 || { echo "FAIL the phone does not run this lane's build (no ckpt_hold)"; exit 1; }
fi
START=$SECONDS
$D ensure >/dev/null 2>&1
$D cmd wait_ready '{"timeout":240}' 260 >/dev/null 2>&1
$D cmd get_settings > "$EV/settings0.json" 2>&1
MODE0="$(python3 -I -c "import json;d=json.load(open('$EV/settings0.json'));print(d.get('result',d)['llm']['mode'])")" || { echo "FAIL cannot read llm.mode"; exit 1; }
CAM0="$(python3 -I -c "import json;d=json.load(open('$EV/settings0.json'));print(d.get('result',d)['camera']['mode'])")" || { echo "FAIL cannot read camera.mode"; exit 1; }
restore() {
  $D cmd set_setting "{\"key\":\"camera.mode\",\"value\":\"$CAM0\"}" >/dev/null 2>&1
  $D cmd ckpt_hold '{"mb":0}' >/dev/null 2>&1
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd mic_isolate '{"on":false}' >/dev/null 2>&1
  $D cmd set_setting "{\"key\":\"llm.mode\",\"value\":\"$MODE0\"}" >/dev/null 2>&1
}
trap restore EXIT
Q=("Say hello in one short sentence." "Tell me one small thing about the number two, in one short sentence." "And one more small thing about the number three, in one short sentence."
   "Now a small thing about the number four, in one short sentence." "Last one: a small thing about the number five, in one short sentence.")
for i in 0 1 2 3 4; do
  xcrun devicectl device copy to --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal \
    --source "$(scripts/make-utterance.sh "${Q[$i]}" --gap-ms 300 --rate 170 --out build/utterances/ckpt-q$i.aiff)" --destination Documents/ckpt-q$i.aiff --quiet >/dev/null 2>&1 \
    || { echo "FAIL copy recording $i"; exit 1; }
done
# The projector must be resident (the camera on request, the default: another check may have left it off); put back on every path out.
$D cmd set_setting '{"key":"camera.mode","value":"onRequest"}' >/dev/null
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd mic_isolate '{"on":true}' >/dev/null
# The model is loaded again so the projector is resident (a shed leaves it dropped until a vision turn needs it) and every run starts from the same state.
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
$D cmd select_model "{\"id\":\"$DEF\",\"force\":true}" 300 > "$EV/select.json" 2>&1 || { echo "FAIL select the default model"; exit 1; }
$D cmd reset_chat >/dev/null
for i in 0 1 2; do $D cmd ckpt_turn "{\"audio\":\"ckpt-q$i.aiff\"}" 140 > "$EV/turn$i.json" 2>&1 || { echo "FAIL turn $i: $(head -c 300 "$EV/turn$i.json")"; exit 1; }; done
$D cmd ckpt_warning '{"timeout":120}' 120 > "$EV/warning-a.json" 2>&1 || { echo "FAIL ckpt_warning (a)"; exit 1; }
$D cmd ckpt_turn '{"audio":"ckpt-q3.aiff"}' 140 > "$EV/turn3.json" 2>&1 || { echo "FAIL turn 3"; exit 1; }
# The amount held for case (b) comes from the app: a quarter of the projector it reports at the settled state, so the projector alone covers the excess
# (the checkpoints together are smaller) and the footprint stays under the 2.06-2.07 GB at which the system warned by itself in the c01 runs: a hold
# that draws its own warnings after the projector is gone leaves an excess only the checkpoints can cover, and they are shed for it (correctly).
X="$(python3 -I -c "import json;d=json.load(open('$EV/warning-a.json'));d=d.get('result',d);print(int(d['detail']['projectorMB']//4))")" || { echo "FAIL cannot read the projector size from case (a)"; exit 1; }
[ "$X" -gt 0 ] || { echo "FAIL the app reports no projector at the settled state"; exit 1; }
$D cmd ckpt_hold "{\"mb\":$X}" 60 > "$EV/hold.json" 2>&1 || { echo "FAIL ckpt_hold"; exit 1; }
$D cmd ckpt_warning '{"timeout":120}' 120 > "$EV/warning-b.json" 2>&1 || { echo "FAIL ckpt_warning (b)"; exit 1; }
$D cmd ckpt_hold '{"mb":0}' 60 > "$EV/release.json" 2>&1
$D cmd ckpt_turn '{"audio":"ckpt-q4.aiff"}' 140 > "$EV/turn4.json" 2>&1 || { echo "FAIL turn 4"; exit 1; }
ELAPSED=$((SECONDS-START))
python3 -I - "$EV" "$X" "$ELAPSED" <<'PY'
import json,sys,itertools
ev,X,elapsed=sys.argv[1],float(sys.argv[2]),int(sys.argv[3])
ld=lambda n:(lambda d:d.get("result",d))(json.load(open(f"{ev}/{n}.json")))
A,H,B,T3,T4=ld("warning-a"),ld("hold"),ld("warning-b"),ld("turn3"),ld("turn4")
bad=[]
def cheapest(d):
    """The cheapest set of {projector, checkpoints} that covers d's excess, recomputed here from what the app held and measured."""
    items=[("projector",d["projectorMB"])]+[(c["kind"],c["mb"]) for c in d["checkpoints"]]
    toks={c["kind"]:c["tokens"] for c in d["checkpoints"]}; top=max(toks.values(),default=0); rate=max(d["readTokensPerSecond"],1e-9)
    if d["excessMB"]<=0.05: return set()
    best=None
    for r in range(len(items)+1):
        for sub in itertools.combinations(items,r):
            names={n for n,_ in sub}; b=sum(m for _,m in sub)
            if b<d["excessMB"]-0.05: continue
            keptT=[toks[k] for k in toks if k not in names]
            reread=sum(toks[k]-max([t for t in keptT if t<toks[k]],default=0) for k in names if k in toks)
            cost=(d["projectorRebuildSeconds"] if "projector" in names else 0)+reread/rate
            key=(round(cost,3),round(b,3))
            if best is None or key<best[0]: best=(key,names)
    return best[1] if best else None
def need(c,m):
    if not c: bad.append(m)
# (a) the settled state
da=A["detail"]
need(A["warnings"]==1,"(a) the handler did not run once")
need(A["beforeState"]["projectorLoaded"] is True,"(a) the projector was not loaded at the settled state")
need(any(c["kind"]=="rolling" for c in A["beforeState"]["checkpoints"]),"(a) no rolling checkpoint was held after 3 turns")
need(da["settledExtraRecorded"] is True,"(a) the app had recorded no settled extra")
# The excess this script expects at the settled state: the plan's available memory less the reading taken at the handler. The readings of an idle
# process drift, so the allowance is the drift this run measured between its two idle readings (before the hold and at case (a)), plus 1 MB of rounding.
noise=abs(H["before"]["availableMB"]-A["before"]["availableMB"])+1
expectA=da["plannedAvailableMB"]-A["before"]["availableMB"]
need(abs(da["excessMB"]-max(expectA,0))<=noise,"(a) the app's excess %s MB is not the %.1f MB this script expects (plan %s less the %.1f MB read at the warning)"%(da["excessMB"],expectA,da["plannedAvailableMB"],A["before"]["availableMB"]))
if expectA<=0.05:
    need(da["shed"]==[],"(a) the settled state is inside the plan (%.1f MB over, allowance %.1f) and shed %s"%(expectA,noise,da["shed"]))
else:
    bytes_shed=sum(c["mb"] for c in da["checkpoints"] if c["kind"] in da["shed"])+(da["projectorMB"] if "projector" in da["shed"] else 0)
    need("rolling" not in da["shed"] and bytes_shed>=expectA-noise,"(a) the settled state is %.1f MB over the plan: shed %s (%.1f MB) must cover it and keep the rolling checkpoint"%(expectA,da["shed"],bytes_shed))
need(any(c["kind"]=="rolling" for c in A["after"]["checkpoints"]),"(a) the rolling checkpoint did not survive")
need(T3["mode"]=="checkpoint" and T3["reused"]>0,"(a) the next turn was not in checkpoint mode: %s"%{k:T3.get(k) for k in("mode","reused","promptTokens")})
drift=da["excessMB"]
# (b) a known amount over the plan
heldMB=H["before"]["availableMB"]-H["after"]["availableMB"]
need(X>noise,"(b) the held amount %s MB is not above the drift %.1f MB"%(X,noise))
need(heldMB>=X-1,"(b) the held allocation took %.1f MB of available memory, asked %s"%(heldMB,X))
db=B["detail"]; a1=B["before"]["availableMB"]; a2=B["settled"]["availableMB"]
# the excess this script expects: the plan's available memory (case (b)'s own: a turn between (a) and (b) may have lowered the settled value) less the available memory it read after the hold; the readings of an idle
# process drift, so the allowance is the drift this run measured between its two idle readings (before the turn and before the hold), plus 1 MB of rounding
expect=db["plannedAvailableMB"]-a1
need(len(db["shed"])>0,"(b) nothing was shed with the footprint %.0f MB over the plan"%heldMB)
freed=a2-a1-B["releasedHeldMB"]   # the held allocation was let go with the handler: its bytes are not the shed's
need(freed>=db["excessMB"]-1,"(b) the readings show %.1f MB freed, the excess was %s MB (returned after %s s)"%(freed,db["excessMB"],B["returnedAfterS"]))
need(abs(db["excessMB"]-expect)<=noise,"(b) the app's excess %s MB is not the %.1f MB this script expects (plan %s less the %.1f MB read at the warning; allowance %.1f)"%(db["excessMB"],expect,db["plannedAvailableMB"],a1,noise))
need(db["excessMB"]<=heldMB+noise,"(b) the excess %s MB is more than the %.1f MB held"%(db["excessMB"],heldMB))
need(cheapest(db) is not None and set(db["shed"])==cheapest(db),"(b) shed %s is not the cheapest covering set %s"%(db["shed"],cheapest(db)))
need(any(c["kind"]=="rolling" for c in B["after"]["checkpoints"]),"(b) the rolling checkpoint did not survive")
need(T4["mode"]=="checkpoint" and T4["reused"]>0,"(b) the next turn was not in checkpoint mode: %s"%{k:T4.get(k) for k in("mode","reused","promptTokens")})
need(elapsed<600,"the run took %d s"%elapsed)
json.dump({"elapsedS":elapsed,"heldMB":round(heldMB,1),"freedMB":round(freed,1),"driftMB":drift,"shedA":da["shed"],"shedB":db["shed"],"excessB":db["excessMB"],
           "turnA":{k:T3.get(k) for k in("mode","reused","promptTokens","prefillMs")},"turnB":{k:T4.get(k) for k in("mode","reused","promptTokens","prefillMs")},"failures":bad},open(f"{ev}/result.json","w"),indent=1)
if bad: print("FAIL "+"; ".join(bad)); sys.exit(1)
print("PASS (a) settled: nothing shed, rolling kept, next turn reused %s tokens; (b) %.0f MB held: shed %s, readings freed %.1f MB, rolling kept, next turn reused %s tokens (%d s)"%(T3["reused"],heldMB,db["shed"],freed,T4["reused"],elapsed))
PY
