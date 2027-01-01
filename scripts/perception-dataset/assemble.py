"""Stage `assemble`: the five files (plus the per-example reasons) from the scenes, the rendered text, the answers and the reflections."""
import collections, datetime as dt, json, os, subprocess, sys
from validate import PROBE
import datetime as dt
from zoneinfo import ZoneInfo


def real_time(tz, s):
    """A local time that exists once: not in a spring-forward gap and not repeated by a fall-back."""
    z = ZoneInfo(tz)
    n = dt.datetime.strptime(s, "%Y-%m-%d %H:%M")
    a = n.replace(tzinfo=z)
    if a.astimezone(dt.timezone.utc).astimezone(z).replace(tzinfo=None) != n:
        return False
    return a.replace(fold=0).utcoffset() == a.replace(fold=1).utcoffset()


def times_of(spec):
    out = [spec["now"], spec.get("lastExchange")]
    for k in ("overheard", "acts", "events"):
        out += [x["t"] for x in spec.get(k, [])]
    if spec.get("glance"):
        out.append(spec["glance"]["t"])
    return [t for t in out if t]



def run(workdir, outdir, commit=""):
    workdir, outdir = os.path.abspath(workdir), os.path.abspath(outdir)
    os.makedirs(outdir, exist_ok=True)
    meta = json.load(open(os.path.join(workdir, "scenes.json")))
    rd = json.load(open(os.path.join(workdir, "rendered.json")))
    report = {r["id"]: r["report"] for r in rd["reports"]}
    memory = {r["id"]: r["memory"] for r in rd["memories"]}
    ans = json.load(open(os.path.join(workdir, "answers.json")))
    specs = json.load(open(os.path.join(workdir, "specs.json")))
    bad_time = set()
    for sp in specs["reports"] + specs["reflections"]:
        if not all(real_time(sp["tz"], t) for t in times_of(sp)):
            bad_time.add(sp["id"].split("-h")[0])
    files = {"train": [], "heldout": []}
    metas = {"train": [], "heldout": []}
    dropped = collections.Counter()
    for m in meta:
        if m["id"] in bad_time:
            dropped["daylight-saving gap or repeat"] += 1
            continue
        if m["label"] == "speak":
            a = ans.get(m["id"], {})
            if not a.get("answer"):
                dropped[m["reason"]] += 1
                continue
            answer = a["answer"]
        else:
            a, answer = {}, "[quiet]"
        hist, kept = [], 0
        for h in m["hist"]:
            if "report" in h:
                hist.append({"role": "user", "content": report["%s-h%d" % (m["id"], h["report"])]})
                kept += 1
            else:
                hist.append(h)
        ex = {"id": m["id"], "memory": memory[m["id"]], "rules": m["rules"], "history": hist, "report": report[m["id"]], "answer": answer}
        if m["call"]:
            ex["calls"] = [m["call"]]
        if a.get("after"):
            ex["after"] = a["after"]
        ex["why"] = m["why"]
        if PROBE.search(json.dumps(ex, ensure_ascii=False)):
            dropped["probe-like text"] += 1
            continue
        files[m["split"]].append(ex)
        metas[m["split"]].append({"id": m["id"], "label": m["label"], "reason": m["reason"], "family": m["family"], "pair": m["pair"], "user": m["uid"], "kept_report": kept > 0, "attempt": a.get("attempt", 0)})
    # a pair whose speak side was dropped no longer flips: its quiet side stays as an ordinary example
    refl = json.load(open(os.path.join(workdir, "reflections-final.json")))
    rf = {"train": [], "heldout": []}
    for r in refl:
        if r["id"] in bad_time or PROBE.search(json.dumps(r, ensure_ascii=False)):
            dropped["reflection dropped (time or probe-like text)"] += 1
            continue
        rf[r["split"]].append({"id": r["id"], "input": r["input"], "output": r["output"]})
        metas.setdefault("refl", []).append({"id": r["id"], "kind": r["kind"], "attempt": r["attempt"], "edited": r.get("edited", False), "split": r["split"]})
    def write(name, rows):
        with open(os.path.join(outdir, name), "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    write("reports.jsonl", files["train"]); write("heldout-reports.jsonl", files["heldout"])
    write("reflections.jsonl", rf["train"]); write("heldout-reflections.jsonl", rf["heldout"])
    write("reports-meta.jsonl", metas["train"] + metas["heldout"])
    write("reflections-meta.jsonl", metas.get("refl", []))
    blob = "".join(open(os.path.join(outdir, n)).read() for n in ("reports.jsonl", "reflections.jsonl", "heldout-reports.jsonl", "heldout-reflections.jsonl", "reports-meta.jsonl"))
    bad = [m.group(0) for m in PROBE.finditer(blob)]
    if bad:
        sys.exit("probe words left in the files: %s" % bad[:5])
    print("assembled:", {k: len(v) for k, v in files.items()}, {k: len(v) for k, v in rf.items()}, "dropped (no valid answer):", dict(dropped), "probe words left:", bad[:5])
