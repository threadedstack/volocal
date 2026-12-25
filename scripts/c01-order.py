#!/usr/bin/env python3
"""The order the C01 keys run on the phone, in batches, so the whole list runs in one session on reviewed code.

  scripts/c01-order.py            prints the batches and the commands

Batch 1 is `0-install` and every key with a mech part: the mech part writes that model's entry into Volocal/Resources/context-calibration.json
(a measurement record, outside the review fingerprint, checked against the recorded evidence by validation/c01-calibration.sh) and does not need it in
the installed build. Then the build is installed again with the calibration bundled (`bash validation/c01.sh 0-install`: it builds, installs, reads the
whole-.app identity back and records it), and batch 2 runs every other key against that identity, each verifying it and failing with "run c01@0-install
first" otherwise. Pairs (turnsa, turnsb) stay adjacent, in order."""
import json, os

keys = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "c01-keys.json")))
names = list(keys["keys"])
first = ["0-install"] + [k for k in names if k != "0-install" and "mech" in keys["keys"][k]["parts"].split("+")]
rest = [k for k in names if k not in first]
print("batch 1 (mech keys, the build as first installed):")
for k in first: print("  scripts/validate-changed.sh c01@%s" % k)
print("re-install with the calibration bundled (not recorded as a pass: the key already passed):")
print("  bash validation/c01.sh 0-install")
print("batch 2 (baseline, turns, override: need the calibration in the installed build):")
for k in rest: print("  scripts/validate-changed.sh c01@%s" % k)
