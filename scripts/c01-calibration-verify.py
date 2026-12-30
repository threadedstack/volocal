#!/usr/bin/env python3
"""The bundled C01 calibration (Volocal/Resources/context-calibration.json) and the evidence it is built from.

The calibration is a measurement record. No key writes it: each key leaves its evidence under docs/ai/evidence/C01/ (<key>-mechanism.json,
<key>-baseline.json, <key>-override.json), and C04's <base key>-c.json gives the model's `c`. This script is the one writer. It replays, in key order, the evidence of every key whose recorded iPhone
pass equals the key's fingerprint NOW (validation/passes/val_c01@<key>.fp == `scripts/checks.py fp val:c01@<key>`; a pass of changed code does not
count) through the real scripts/c01-calibration.py (a copy of it, writing into a temporary tree).

  scripts/c01-calibration-verify.py                 verify: exit 1 when the bundled file differs from the replay
  scripts/c01-calibration-verify.py --apply         write the replay into the bundled file (after the mech keys; the result is committed and reviewed)
  scripts/c01-calibration-verify.py --file <path>   verify <path> instead of the bundled file (the negative self-test of validation/c01-calibration.sh)"""
import json, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EVIDENCE = os.path.join(ROOT, "docs", "ai", "evidence", "C01")
CHUNK_EVIDENCE = os.path.join(ROOT, "docs", "ai", "evidence", "C04")
PASSES = os.path.join(ROOT, "validation", "passes")
BUNDLED = os.path.join(ROOT, "Volocal", "Resources", "context-calibration.json")
WRITER = os.path.join(ROOT, "scripts", "c01-calibration.py")


def passed_keys():
    """Keys whose iPhone pass record equals the fingerprint the key has now."""
    out = []
    for n in os.listdir(PASSES):
        if n.startswith("val_c01@") and n.endswith(".fp") and not n.endswith(".sim.fp"):
            k = n[len("val_c01@"):-len(".fp")]
            if k == "0-install": continue
            now = subprocess.run([sys.executable, "-I", os.path.join(ROOT, "scripts", "checks.py"), "fp", "val:c01@" + k], capture_output=True, text=True, cwd=ROOT).stdout.strip()
            if now and now == open(os.path.join(PASSES, n)).readline().strip(): out.append(k)
    return sorted(out)


def load(p):
    d = json.load(open(p))
    return d.get("result", d)


TIMINGS = ("prewarmGainMs", "baseline", "baselineOverride")


def untimed(cal):
    """The calibration without its timings: a time never repeats from run to run, so none is compared or bundled."""
    for m in cal.get("models", {}).values():
        for k in TIMINGS: m.pop(k, None)
    return cal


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
            # `c` of the model's notes: C04's planted-fact run records the largest source a note passed with (`validation/c04.sh`, `<base>-c.json`)
            c = os.path.join(CHUNK_EVIDENCE, f"{base}-c.json")
            if os.path.exists(c): run("chunk", base, c)
        return untimed(json.load(open(out)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    global BUNDLED
    if "--file" in sys.argv: BUNDLED = sys.argv[sys.argv.index("--file") + 1]
    want = replay()
    if "--apply" in sys.argv:
        with open(BUNDLED, "w") as f:
            json.dump(want, f, indent=2, sort_keys=True); f.write("\n")
        print("applied the replay of %d passed key(s) to" % len(passed_keys()), BUNDLED); return 0
    have = untimed(json.load(open(BUNDLED)))
    if have == want:
        print("context-calibration.json equals what the recorded evidence of the passed keys produces (%d key(s))" % len(passed_keys())); return 0
    print("context-calibration.json does not match the recorded evidence of the passed keys")
    for m in sorted(set(have.get("models", {})) | set(want.get("models", {}))):
        a, b = have.get("models", {}).get(m), want.get("models", {}).get(m)
        if a != b: print("  %s\n    bundled : %s\n    replayed: %s" % (m, json.dumps(a, sort_keys=True), json.dumps(b, sort_keys=True)))
    return 1


sys.exit(main())
