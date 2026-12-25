#!/usr/bin/env bash
# CKPT: a memory warning at the full window with the camera on frees only what the process is beyond its design point, the cheapest rebuild first
# (docs/ai/initial-spec.md, Memory warning rev 3.6). On the iPhone: the default model at its automatic size, the window full, the projector up,
# one real warning; asserts (from the app's own `lastWarning.detail`) that the excess is the arithmetic of the design point, that what was shed
# covers it and does not reach the rolling checkpoint while the projector covers it, and that the turns after the full read run in checkpoint mode.
# The window is filled and the turns are run by `validation/c01.sh <default>+turns` (the build is installed by `validation/c01.sh 0-install`).
# Usage: validation/ckpt.sh
# covers: Volocal/LLM/WarningShedding.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextSizing.swift
# covers: Volocal/Debug/HarnessCommandsContext.swift Volocal/Debug/HarnessCommandsMemory.swift validation/c01.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence: docs/ai/evidence/C01/qwen3.5-2b-q4_k_s+turns-turns.json (written by c01.sh), docs/ai/evidence/CKPT/shed.json.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
KEY="qwen3.5-2b-q4_k_s+turns"
validation/c01.sh "$KEY" || { echo "FAIL the c01 turns run failed"; exit 1; }
mkdir -p docs/ai/evidence/CKPT
python3 -I - "docs/ai/evidence/C01/$KEY-turns.json" docs/ai/evidence/CKPT/shed.json <<'PY'
import json,sys
r=json.load(open(sys.argv[1])); r=r.get("result",r)
bad=[]
def need(c,m):
    if not c: bad.append(m)
n=r.get("memoryWarningsDuringTurns",0)
need(n>=1,"no memory warning arrived at the full window with the camera on: the shed cannot be asserted")
lw=r.get("lastWarning",{}); hist=lw.get("history",[])
need(len(hist)==n,"the app reported %d warning details for %d warnings"%(len(hist),n))
for d in hist:
    limit=4096.0
    pa=limit-(d["plannedFootprintMB"]+d["checkpointMB"]+d["settledExtraMB"])
    need(abs(d["plannedAvailableMB"]-pa)<=0.3,"planned available %s is not limit - (plan + checkpoints + extra) = %.1f"%(d["plannedAvailableMB"],pa))
    ex=max(0.0,d["plannedAvailableMB"]-d["availableMB"])
    need(abs(d["excessMB"]-ex)<=0.3,"excess %s is not planned available - available = %.1f"%(d["excessMB"],ex))
    need(d["shedMB"]>=d["excessMB"]-0.3,"shed %s MB does not cover the excess %s MB"%(d["shedMB"],d["excessMB"]))
    need((d["excessMB"]>0.3)==bool(d["shed"]),"shed %s does not match excess %s MB"%(d["shed"],d["excessMB"]))
    if d["excessMB"]<=d["projectorMB"]: need("rolling" not in d["shed"],"the rolling checkpoint was shed while the projector covers the excess")
    if "rolling" not in d["shed"]: need(any(c["kind"]=="rolling" for c in d["checkpoints"]) or d["checkpointMB"]==0,"inconsistent checkpoint report")
need(r.get("rollingCheckpointKeptAfterFullRead") is True or any("rolling" in d["shed"] for d in hist),"the rolling checkpoint did not survive and was not shed")
d=hist[-1] if hist else {"shed":[],"excessMB":0,"plannedAvailableMB":0,"availableMB":0}
t=r.get("turns",{}).get("turnReuse",[])
need(len(t)>=2,"fewer than 2 follow-up turns ran")
for x in t:
    need(x.get("mode")=="checkpoint" and x.get("reused",0)>=0.9*x.get("promptTokens",1),"follow-up turn did not reuse the window: %s"%{k:x.get(k) for k in("mode","reused","promptTokens","prefillMs")})
json.dump({"warnings":n,"lastWarning":lw,"turnReuse":[{k:x.get(k) for k in("mode","reused","promptTokens","prefillMs","firstTokenMs","projectorLoaded")} for x in t]},open(sys.argv[2],"w"),indent=1)
if bad: print("FAIL "+"; ".join(bad)); sys.exit(1)
print("PASS warning at the full window shed %s (excess %s MB, planned available %s MB, available %s MB); follow-up turns reused the window"%(d["shed"] or "nothing",d["excessMB"],d["plannedAvailableMB"],d["availableMB"]))
PY
