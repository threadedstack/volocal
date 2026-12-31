#!/usr/bin/env python3
"""Measure every tool-call probability table of docs/ai/evidence/T04/call-calibration.json on the iPhone (tool_decide, the model loaded)
and rewrite that file in the structure MemoryCallThresholdTests and KnowledgeCallThresholdTests decode. Takes the device lock's owner from
VOLOCAL_LOCK_OWNER as device.sh does; the model must already be loaded on the phone (the script selects none).

  python3 -I scripts/call-calibrate.py                 # measure all tables, write the file (model name from CALC_MODEL, default volocal-v5)
  python3 -I scripts/call-calibrate.py --refit FILE    # only recompute the five thresholds from FILE and print them

Before measuring: timeline_erase, reset_chat, tool_debug look:true; afterwards tool_debug look:false.
"""
import json, subprocess, sys, os

R = "VolocalTests/Resources/"
OUT = "docs/ai/evidence/T04/call-calibration.json"
METHOD = 'tool_decide on the iPhone with the model loaded and `tool_debug look:true`, in batches of 12: p(call opener) at the last prompt token for every phrase; counts are p >= the threshold'
SETS = {'both-memory': 'tools [look, search_memory] over memory-phrases.json (core, calibration, held-out)', 'both-look': 'tools [look, search_memory] over tool-phrases.json (core, calibration, held-out)', 'memory': 'tools [search_memory] over memory-phrases.json (core, calibration, held-out)', 'camera': 'tools [search_memory] over the camera set of memory-phrases.json'}
RULE = 'calibratedThreshold: the largest gap between the share of should-call rows (memory, look) that call and the share of none rows that call, over the core and calibration rows of both-memory and both-look together; memoryOnlyThreshold: the same over the memory set; twoToolThreshold: over two-tools; threeToolThreshold: over the union of three-tools, three-memory and three-look (should-call: knowledge, memory, look); debugOrderThreshold: the union of debug-order, debug-memory, debug-look. Steps of 0.01, ties to the higher value.'
STATE = 'memory erased (`timeline_erase`) and a fresh chat before the run: the prompt carries no `Earlier:` block (a run with notes in the memory block gives different probabilities)'
K_METHOD = 'tool_decide on the iPhone with the model loaded and `tool_debug look:true`, in batches of 12, over VolocalTests/Resources/knowledge-phrases.json (core 12, calibration 42, held-out 36): p(call opener) at the last prompt token for every phrase; counts are p >= the threshold. Rows expect knowledge, memory (both should call) or none.'
K_SETS = {'two-tools': 'tools [search_memory, knowledge_search]', 'three-tools': 'tools [look, search_memory, knowledge_search]'}
K_THREE_SETS = {'three-tools': 'tools [look, search_memory, knowledge_search] over knowledge-phrases.json (the `table` set of that name)', 'three-memory': 'the same tools over memory-phrases.json', 'three-look': 'the same tools over tool-phrases.json', 'debug-order': 'tools [search_memory, knowledge_search, look] over knowledge-phrases.json', 'debug-memory': 'the Debug order over memory-phrases.json', 'debug-look': 'the Debug order over tool-phrases.json'}
EXTRA_NOTE = 'Offers whose threshold is `openerThreshold`, measured the same way: `look` alone over tool-phrases.json and `[look, search_memory]` over knowledge-phrases.json.'

LOOK, MEM, KNOW = "look", "search_memory", "knowledge_search"
GROUPS = ("core", "calibration", "heldout")


def cmd(name, args, timeout=600):
    p = subprocess.run(["scripts/device.sh", "cmd", name, json.dumps(args), str(timeout)], capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit("harness command %s failed: %s%s" % (name, p.stdout.strip(), p.stderr.strip()))
    d = json.loads(p.stdout)
    if isinstance(d, dict) and d.get("error"):
        sys.exit("harness command %s failed: %s" % (name, d["error"]))
    return d.get("result", d)


def load(name):
    return json.load(open(R + name))


def flat(f, with_group):
    d = load(f)
    return [{"group": g, "expect": p["expect"], "text": p["text"]} for g in GROUPS for p in d[g]]


def measure(setname, tools, rows, with_group, label=None):
    out = []
    for i in range(0, len(rows), 12):
        batch = rows[i:i + 12]
        r = cmd("tool_decide", {"texts": [b["text"] for b in batch], "tools": tools})
        assert r["tools"] == tools, r["tools"]
        for b, x in zip(batch, r["rows"]):
            assert x["text"] == b["text"]
            row = {"set": label or setname}
            if with_group:
                row["group"] = b["group"]
            row.update({"expect": b["expect"], "p": x["p"], "text": b["text"]})
            out.append(row)
    print(setname, "done", len(out), file=sys.stderr)
    return out


def fitted(rows):
    """The rule: on core and calibration (a row's group, else the first 54 of its 90-row set), the value (steps of 0.01) with the largest gap between the share of should-call rows that call and the share of `none` rows that call; ties to the higher."""
    pos = [r for r in rows if r["expect"] != "none"]
    neg = [r for r in rows if r["expect"] == "none"]
    best = (-9.0, 0.0)
    for i in range(1, 100):
        v = i / 100
        gap = sum(r["p"] >= v for r in pos) / len(pos) - sum(r["p"] >= v for r in neg) / len(neg)
        if gap >= best[0] - 1e-12:
            best = (gap, v)
    return best[1]


def fit(*tables):
    rows = []
    for t in tables:
        rows += [r for j, r in enumerate(t) if (r["group"] != "heldout" if "group" in r else j < 54)]
    return fitted(rows)


def thresholds(d):
    t, k = d["table"], d["knowledge"]
    tt = k["threeToolTable"]
    return {"calibratedThreshold": fit(t["both-memory"], t["both-look"]), "memoryOnlyThreshold": fit(t["memory"]),
            "twoToolThreshold": fit(k["table"]["two-tools"]), "threeToolThreshold": fit(k["table"]["three-tools"], tt["three-memory"], tt["three-look"]),
            "debugOrderThreshold": fit(tt["debug-order"], tt["debug-memory"], tt["debug-look"])}


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--refit":
        for k, v in thresholds(json.load(open(sys.argv[2]))).items():
            print(k, v)
        return
    if len(sys.argv) != 1:
        sys.exit("usage: call-calibrate.py [--refit FILE]")
    mem, tool, know = load("memory-phrases.json"), load("tool-phrases.json"), load("knowledge-phrases.json")
    memrows, toolrows, knowrows = flat("memory-phrases.json", 0), flat("tool-phrases.json", 0), flat("knowledge-phrases.json", 0)
    camrows = [{"expect": p["expect"], "text": p["text"]} for p in mem["camera"]]
    assert len(mem["camera"]) == 4 and all(len(r) == 90 for r in (memrows, toolrows, knowrows))
    cmd("tool_decide", {"texts": [memrows[0]["text"]], "tools": [MEM]}, 600)   # fails with the harness's own message when the model is not loaded
    cmd("timeline_erase", {})
    cmd("reset_chat", {})
    cmd("tool_debug", {"look": True})
    try:
        table = {"both-memory": measure("both-memory", [LOOK, MEM], memrows, False), "both-look": measure("both-look", [LOOK, MEM], toolrows, False),
                 "memory": measure("memory", [MEM], memrows, False), "camera": measure("camera", [MEM], camrows, False)}
        kt = {"two-tools": measure("two-tools", [MEM, KNOW], knowrows, True), "three-tools": measure("three-tools", [LOOK, MEM, KNOW], knowrows, True)}
        tt = {"three-memory": measure("three-memory", [LOOK, MEM, KNOW], memrows, True), "three-look": measure("three-look", [LOOK, MEM, KNOW], toolrows, True),
              "debug-order": measure("debug-order", [MEM, KNOW, LOOK], knowrows, True), "debug-memory": measure("debug-memory", [MEM, KNOW, LOOK], memrows, True),
              "debug-look": measure("debug-look", [MEM, KNOW, LOOK], toolrows, True)}
        extra = {"look-only": measure("look-only", [LOOK], toolrows, True),
                 "look-memory-knowledge-phrases": measure("look-memory-knowledge-phrases", [LOOK, MEM], knowrows, True, "look-memory-knowledgephrases")}
    finally:
        cmd("tool_debug", {"look": False})
    d = {"model": os.environ.get("CALC_MODEL", "volocal-v5"), "method": METHOD, "sets": SETS, "calibratedThreshold": {}, "memoryOnlyThreshold": {}, "table": table,
         "knowledge": {"model": os.environ.get("CALC_MODEL", "volocal-v5"), "method": K_METHOD, "sets": K_SETS, "twoToolThreshold": {}, "table": kt, "threeToolThreshold": {},
                       "debugOrderThreshold": {}, "threeToolSets": K_THREE_SETS, "threeToolTable": tt},
         "extra": {"note": EXTRA_NOTE, "table": extra}, "rule": RULE, "state": STATE}
    th = thresholds(d)
    d["calibratedThreshold"]["value"] = th["calibratedThreshold"]
    d["memoryOnlyThreshold"]["value"] = th["memoryOnlyThreshold"]
    for k in ("twoToolThreshold", "threeToolThreshold", "debugOrderThreshold"):
        d["knowledge"][k]["value"] = th[k]
    json.dump(d, open(OUT, "w"), indent=1, ensure_ascii=False)
    for k, v in th.items():
        print(k, v)


main()
