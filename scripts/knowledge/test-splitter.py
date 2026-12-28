#!/usr/bin/env python3
"""Checks the pack builder's splitter against VolocalTests/Resources/passage-fixture.json (the same file the Swift splitter's test reads)."""
import sys
sys.dont_write_bytecode = True
import importlib.util, json, pathlib

here = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("build_pack", here / "build-pack.py")
bp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bp)
fixture = json.loads((here.parents[1] / "VolocalTests/Resources/passage-fixture.json").read_text())
bad = 0
for c in fixture["cases"]:
    got = bp.split_passages(c["text"])
    if got != c["passages"]:
        bad += 1
        print("FAIL", c["name"]); print("  expected", c["passages"]); print("  got     ", got)
print(f"{len(fixture['cases']) - bad}/{len(fixture['cases'])} cases pass")
sys.exit(1 if bad else 0)
