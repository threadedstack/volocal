#!/usr/bin/env bash
# D01: HEAD every catalog download URL (the entry's `download` when it has one, else the Hugging Face resolve/main URL), redirects followed; each must be 200 with Content-Length == sizeBytes.
# Usage: scripts/verify-catalog.sh [out-file]
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
OUT="${1:-docs/ai/evidence/D01/D01-catalog-verify.txt}"; mkdir -p "$(dirname "$OUT")"
python3 - "$OUT" <<'PY'
import json, sys, urllib.request
doc = json.load(open("Volocal/Resources/model-catalog.json"))
class NoRedir(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
bad = 0; lines = []
# models and (V01) their projectors
items = []
for e in doc["entries"]:
    items.append(e)
    if e.get("mmproj"): items.append(e["mmproj"])
for e in items:
    url = e.get("download") or f"https://huggingface.co/{e['hfRepo']}/resolve/main/{e['hfFilename']}"
    try:

        r = urllib.request.urlopen(urllib.request.Request(url, method="HEAD", headers={"User-Agent": "Volocal/1.0"}), timeout=30)
        status, length = r.status, int(r.headers.get("Content-Length", -1))
    except Exception as ex:
        status, length = getattr(ex, "code", 0), -1
    ok = status == 200 and length == e["sizeBytes"]
    bad += not ok
    lines.append(f"{'OK  ' if ok else 'FAIL'} {status} {length} expected={e['sizeBytes']} {e['hfRepo']}/{e['hfFilename']}")
open(sys.argv[1], "w").write("\n".join(lines) + "\n"); print("\n".join(lines))
sys.exit(1 if bad else 0)
PY
