#!/usr/bin/env bash
# The bundled C01 calibration (Volocal/Resources/context-calibration.json) must be exactly what the recorded phone evidence of the passed C01 keys
# produces (scripts/c01-calibration-verify.py replays the evidence of the keys whose pass equals their fingerprint now, through the real writer). It is a measurement record: a hand edit, an entry from a key that
# has not passed, or an entry whose evidence changed fails here. No key writes the file: it is applied from the mech evidence after the mech keys
# (`scripts/c01-calibration-verify.py --apply`), committed and reviewed.
# target: sim
# covers: Volocal/Resources/context-calibration.json docs/ai/evidence/C01 scripts/c01-calibration-verify.py scripts/c01-calibration.py scripts/checks.py
set -uo pipefail
cd "$(cd "$(dirname "$0")/.." && pwd)"
python3 -I scripts/c01-calibration-verify.py || exit 1
# The check bites: a hand-edited copy of the file must fail it.
T="$(mktemp)"; trap 'rm -f "$T"' EXIT
python3 -I - "$T" <<'PY'
import json,sys
d=json.load(open("Volocal/Resources/context-calibration.json"))
d["models"]["hand-edited-model"]={"arch":"x","mechanism":1}
json.dump(d,open(sys.argv[1],"w"))
PY
if python3 -I scripts/c01-calibration-verify.py --file "$T" >/dev/null 2>&1; then echo "FAIL a hand-edited calibration passed the check"; exit 1; fi
echo "PASS a hand-edited calibration fails the check"
