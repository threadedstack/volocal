#!/usr/bin/env python3
"""The order the C01 keys run on the phone, in batches, so the whole list runs on reviewed code.

  scripts/c01-order.py            prints the batches and the commands

Batch 1 is `0-install` and every key with a mech part: mech keys write evidence only (docs/ai/evidence/C01/), so the whole batch runs on the one
reviewed build. Then the calibration is built from that evidence (`scripts/c01-calibration-verify.py --apply`), committed, and reviewed as one mechanical
confirmation (bundled file == replay of passed keys' evidence). Then `0-install` runs again (it records the SHA-256 of the calibration file bundled in
the new build), and batch 2 runs every other key; each verifies the recorded build, this lane's fingerprint and that calibration hash, and fails with
"reinstall" otherwise. Pairs (turnsa, turnsb) stay adjacent, in order."""
import json, os

keys = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "c01-keys.json")))
scope_file = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "validation", "scope.json")
scope = json.load(open(scope_file)).get("c01") if os.path.exists(scope_file) else None   # validation/scope.json: the keys that exist
names = [k for k in keys["keys"] if scope is None or k in scope]
first = ["0-install"] + [k for k in names if k != "0-install" and "mech" in keys["keys"][k]["parts"].split("+")]
rest = [k for k in names if k not in first]
print("batch 1 (mech keys: evidence only, one reviewed build):")
for k in first: print("  scripts/validate-changed.sh c01@%s" % k)
print("then build the calibration from that evidence, commit it, have it reviewed (bundled == replay), and install the build that bundles it:")
print("  python3 -I scripts/c01-calibration-verify.py --apply     # then commit Volocal/Resources/context-calibration.json")
print("  bash validation/c01.sh 0-install")
print("batch 2 (baseline, turns, override: need the calibration in the installed build):")
for k in rest: print("  scripts/validate-changed.sh c01@%s" % k)
