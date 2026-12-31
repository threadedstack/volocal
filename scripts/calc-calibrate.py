#!/usr/bin/env python3
"""Measure the call probability of every offer that holds `calculate` (tool_decide on the phone, the model loaded) and write the table the cut-off is chosen on:
VolocalTests/Resources/calculate-call-calibration.json (calculate plan, section 9). Takes the device lock's owner from VOLOCAL_LOCK_OWNER as device.sh does.

  scripts/calc-calibrate.py            # measure all three offers and the probes, write the table
The phrases: knowledge-phrases.json (core 12, calibration 42, heldout 36; its sums expect `calculate` here), calculate-phrases.json (calibration 12, heldout 8)
and the camera phrases of tool-phrases.json (only in the offers with `look`, expecting `look`; measured without `look` as a probe, not in the rule's table). The probes are measured and written but not counted.
"""
import json, subprocess, sys, os

R = "VolocalTests/Resources/"
SUMS = {"What's two plus two?", "What's the square root of 144?", "What's seven times eight?", "Add 125 and 380."}
OFFERS = {
    "three-tools": ["search_memory", "knowledge_search", "calculate"],
    "look-last": ["search_memory", "knowledge_search", "calculate", "look"],
    "look-first": ["look", "search_memory", "knowledge_search", "calculate"],
}
PROBES = ["What did I tell you earlier about the name of my pet axolotl? It is not in this conversation, so look it up.", "How tall is Mount Everest?",
          "Translate hello into Spanish."]


def cmd(name, args, timeout=600):
    out = subprocess.run(["scripts/device.sh", "cmd", name, json.dumps(args), str(timeout)], capture_output=True, text=True, check=True).stdout
    d = json.loads(out)
    return d.get("result", d)


def phrases():
    k = json.load(open(R + "knowledge-phrases.json"))
    c = json.load(open(R + "calculate-phrases.json"))
    t = json.load(open(R + "tool-phrases.json"))
    rows = []
    for g in ("core", "calibration", "heldout"):
        for p in k[g]:
            rows.append({"group": g, "expect": "calculate" if p["text"] in SUMS else p["expect"], "text": p["text"], "kind": "knowledge-phrases"})
        if g in c:
            for p in c[g]:
                rows.append({"group": g, "expect": "calculate", "text": p["text"], "kind": "calculate-phrases"})
        for p in t[g]:
            if p["expect"] == "look":
                rows.append({"group": g, "expect": "look", "text": p["text"], "kind": "tool-phrases"})
    return rows


def fitted(rows):
    """The rule: on core and calibration, the value (steps of 0.01) with the largest gap between the share of should-call phrases that call and the share of `none` phrases that call; ties to the higher."""
    fit = [r for r in rows if r["group"] != "heldout"]
    pos = [r for r in fit if r["expect"] != "none"]
    neg = [r for r in fit if r["expect"] == "none"]
    best = (-9.0, 0.0)
    for i in range(1, 100):
        v = i / 100
        gap = sum(r["p"] >= v for r in pos) / len(pos) - sum(r["p"] >= v for r in neg) / len(neg)
        if gap >= best[0] - 1e-12:
            best = (gap, v)
    return best[1]


def main():
    rows = phrases()
    table = {}
    for name, tools in OFFERS.items():
        out = []
        used = [r for r in rows if r["expect"] != "look" or "look" in tools]   # the camera phrases belong to `look`: with it absent they are not in the rule's table
        for i in range(0, len(used), 12):
            batch = used[i:i + 12]
            r = cmd("tool_decide", {"texts": [b["text"] for b in batch], "tools": tools})
            assert r["tools"] == tools, r["tools"]
            for b, x in zip(batch, r["rows"]):
                assert x["text"] == b["text"]
                out.append({"set": name, "group": b["group"], "expect": b["expect"], "p": x["p"], "text": b["text"]})
        table[name] = out
        print(name, "done", len(out), file=sys.stderr)
    probes = {}
    cams = [r["text"] for r in rows if r["expect"] == "look"]
    cam = []
    for i in range(0, len(cams), 12):
        r = cmd("tool_decide", {"texts": cams[i:i + 12], "tools": OFFERS["three-tools"]})
        cam += [{"p": x["p"], "call": x["call"], "top": x["top"], "text": x["text"]} for x in r["rows"]]
    probes["camera-phrases-without-look"] = cam
    for name, tools in OFFERS.items():
        r = cmd("tool_decide", {"texts": PROBES, "tools": tools})
        probes[name] = [{"p": x["p"], "call": x["call"], "top": x["top"], "text": x["text"]} for x in r["rows"]]
    json.dump({"model": os.environ.get("CALC_MODEL", "volocal-v5"), "method": "tool_decide on the iPhone with the model loaded, tools in the order of each set, in batches of 12, over knowledge-phrases.json (its sums expect calculate), calculate-phrases.json and the camera phrases of tool-phrases.json: p(call opener) at the last prompt token for every phrase.",
               "sets": {k: "tools " + str(v) for k, v in OFFERS.items()}, "threshold": {"value": fitted(table["three-tools"])}, "lookLastThreshold": {"value": fitted(table["look-last"])}, "lookFirstThreshold": {"value": fitted(table["look-first"])}, "table": table, "probes": probes},
              open(R + "calculate-call-calibration.json", "w"), indent=1, ensure_ascii=False)


main()
