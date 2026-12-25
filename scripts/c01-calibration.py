#!/usr/bin/env python3
"""Merges what C01 measured for one model into Volocal/Resources/context-calibration.json.

  scripts/c01-calibration.py mechanism <key> <result.json>   # the `mechanism` part of validation/c01.sh's evidence
  scripts/c01-calibration.py baseline  <key> <result.json>   # {"engine": ..., "turns": ..., "turnsOverride"?: ...}
  scripts/c01-calibration.py chunk     <key> <result.json>   # C04's planted-fact run: {"noteChunkTokens": c} (the largest source a note of the model passed with)

The keys are the catalog keys of validation/c01.sh (scripts/c01-model.py --list). The file layout is
`ContextCalibration` in Volocal/LLM/ContextProbe.swift."""
import json, os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PATH = os.path.join(ROOT, "Volocal", "Resources", "context-calibration.json")


def load(p):
    d = json.load(open(p))
    return d.get("result", d)


def turns_baseline(t, e=None):
    reuse = (t.get("turns", {}).get("turnReuseSummary", {}) or {})
    b = {
        "nCtx": t.get("nCtx", 0),
        "firstTokenMs": (reuse.get("firstTokenMs") or {}).get("p50"),
        "firstAudioMs": (reuse.get("firstAudioMs") or {}).get("p50"),
    }
    if e:
        stop = [x for x in (e.get("stopAlone", {}).get("max"), e.get("stopWithSTT", {}).get("max")) if x is not None]
        b.update({"readTokensPerSecond": e.get("readTokensPerSecondFull"),
                  "stopLatencyMs": max(stop) if stop else None, "footprintMB": e.get("footprintFullSingleMB")})
    return {k: v for k, v in b.items() if v is not None}


def main():
    kind, key, src = sys.argv[1:4]
    cal = json.load(open(PATH))
    models = cal.setdefault("models", {})
    cur = models.get(key, {})
    r = load(src)
    if kind == "mechanism":
        v = r.get("verdict", {})
        pb = r.get("prewarmBoundary", {})
        pw = r.get("prewarm", {})
        ip = r.get("inPlace", {})
        cur.update({
            "arch": r.get("arch", cur.get("arch", "")),
            "trimAccepted": v.get("trimAccepted"),
            "systemTrimAccepted": v.get("systemTrimAccepted"),
            "inPlaceReplyIdentical": ip.get("replyIdentical"),
            "inPlaceCommonTokens": ip.get("commonTokens"),
            "mechanism": v.get("mechanism"),
            "swapWay": v.get("swapWay"),
            "prewarmBoundaryExact": pb.get("exact"),
            "prewarmGainMs": pw.get("gainMs"),
        })
    elif kind == "baseline":
        # An invocation carries the engine part (probe), the turns part, or both; what it lacks keeps its earlier value.
        e, t = r.get("engine"), r.get("turns")
        cur.setdefault("arch", (e or t or {}).get("arch", ""))
        new = {}
        if t: new.update(turns_baseline(t))
        if e:
            new.update(turns_baseline({"nCtx": e.get("nCtx", 0)}, e))
            if t: new["nCtx"] = t.get("nCtx", new.get("nCtx", 0))
        old = cur.get("baseline", {})
        cur["baseline"] = {**old, **new}
    elif kind == "override":
        t = r.get("turnsOverride", {})
        cur.setdefault("arch", t.get("arch", ""))
        cur["baselineOverride"] = turns_baseline(t)
    elif kind == "chunk":
        c = r.get("noteChunkTokens")
        if not isinstance(c, int) or c <= 0:
            sys.exit("no noteChunkTokens in %s" % src)
        cur["noteChunkTokens"] = c
    else:
        sys.exit("kind: mechanism | baseline | override | chunk")
    cur = {k: v for k, v in cur.items() if v is not None}
    models[key] = cur
    cal["version"] = 1
    with open(PATH, "w") as f:
        json.dump(cal, f, indent=2, sort_keys=True)
        f.write("\n")


main()
