#!/usr/bin/env python3
"""Fails when Volocal/Resources/context-calibration.json is not exactly what the recorded C01 evidence produces.

The calibration file is a measurement record. It is written only by validation/c01.sh (through scripts/c01-calibration.py) after a key passed on
the phone. This check replays that: for every key that has an iPhone pass in validation/passes (val_c01@<key>.fp), in key order, the evidence of
that key under docs/ai/evidence/C01/ (<key>-mechanism.json, <key>-baseline.json, <key>-override.json) goes through the real
scripts/c01-calibration.py (a copy of it, writing into a temporary tree), and the result must equal the bundled file. A hand edit, an entry from a
key that has not passed, or an entry whose evidence changed, fails.

  scripts/c01-calibration-verify.py            exit 1 on any difference, printing it
  scripts/c01-calibration-verify.py --write    writes the replayed file (use after a pass; the check then passes)"""
import json, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EVIDENCE = os.path.join(ROOT, "docs", "ai", "evidence", "C01")
PASSES = os.path.join(ROOT, "validation", "passes")
BUNDLED = os.environ.get("C01_CAL_FILE") or os.path.join(ROOT, "Volocal", "Resources", "context-calibration.json")   # the override is for the negative self-test
WRITER = os.path.join(ROOT, "scripts", "c01-calibration.py")


def passed_keys():
    out = []
    for n in os.listdir(PASSES):
        if n.startswith("val_c01@") and n.endswith(".fp") and not n.endswith(".sim.fp"):
            k = n[len("val_c01@"):-len(".fp")]
            if k != "0-install": out.append(k)
    return sorted(out)


def load(p):
    d = json.load(open(p))
    return d.get("result", d)


def replay():
    tmp = tempfile.mkdtemp(prefix="c01-cal-")
    try:
        os.makedirs(os.path.join(tmp, "scripts")); os.makedirs(os.path.join(tmp, "Volocal", "Resources"))
        shutil.copy(WRITER, os.path.join(tmp, "scripts", "c01-calibration.py"))
        out = os.path.join(tmp, "Volocal", "Resources", "context-calibration.json")
        json.dump({"models": {}, "version": 1}, open(out, "w"))

        def run(kind, base, src):
            subprocess.run([sys.executable, "-I", os.path.join(tmp, "scripts", "c01-calibration.py"), kind, base, src], check=True, capture_output=True)

        for key in passed_keys():
            base = key.split("+")[0]
            m = os.path.join(EVIDENCE, f"{key}-mechanism.json")
            b = os.path.join(EVIDENCE, f"{key}-baseline.json")
            o = os.path.join(EVIDENCE, f"{key}-override.json")
            if os.path.exists(m): run("mechanism", base, m)
            # the script merges a baseline only when the key had an engine or turns part: the evidence file then carries one
            if os.path.exists(b) and any(k in load(b) for k in ("engine", "turns")): run("baseline", base, b)
            if os.path.exists(o): run("override", base, o)
        return json.load(open(out))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    want = replay()
    if "--write" in sys.argv:
        with open(BUNDLED, "w") as f:
            json.dump(want, f, indent=2, sort_keys=True); f.write("\n")
        print("wrote", BUNDLED); return 0
    have = json.load(open(BUNDLED))
    if have == want:
        print("context-calibration.json equals what the recorded evidence of the passed keys produces (%d key(s))" % len(passed_keys())); return 0
    print("context-calibration.json does not match the recorded evidence of the passed keys")
    for m in sorted(set(have.get("models", {})) | set(want.get("models", {}))):
        a, b = have.get("models", {}).get(m), want.get("models", {}).get(m)
        if a != b: print("  %s\n    bundled : %s\n    replayed: %s" % (m, json.dumps(a, sort_keys=True), json.dumps(b, sort_keys=True)))
    return 1


sys.exit(main())
