#!/usr/bin/env bash
# covers: Volocal/Models/ModelCatalog.swift Volocal/Models/DeviceTier.swift Volocal/Resources/model-catalog.json Volocal/Debug/HarnessCommandsCatalog.swift scripts/verify-catalog.sh
# D01 on-device: the bundled catalog reaches the phone, tier is "mid" with ~6 GB RAM, recommended entries carry a fit, default first;
# every catalog URL is live with the declared size.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/D01; mkdir -p "$EV"
scripts/verify-catalog.sh "$EV/D01-catalog-verify.txt"
scripts/device.sh deploy > "$EV/D01-deploy.log" 2>&1
scripts/device.sh cmd wait_ready '{"timeout":120}' 140 > /dev/null
scripts/device.sh cmd list_models '{"catalog":true}' | tee "$EV/D01-catalog.json" | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d.get("result", d)
assert d["deviceTier"] == "mid", d["deviceTier"]
assert d["identifier"] == "iPhone14,3", d["identifier"]
assert 5.5e9 <= d["ramBytes"] <= 6.5e9, d["ramBytes"]
rec = d["recommended"]; assert rec and all("fit" in r and r["fit"]["verdict"] != "over" for r in rec)
assert rec[0]["id"] == d["defaultID"], rec[0]["id"]
assert all(r["fit"]["needBytes"] <= 0.85 * d["ceilingBytes"] for r in rec)
assert len(d["entries"]) == len(json.load(open("Volocal/Resources/model-catalog.json"))["entries"]), len(d["entries"])
print("OK tier=%s ram=%d recommended=%d ceiling=%d" % (d["deviceTier"], d["ramBytes"], len(rec), d["ceilingBytes"]))
'
scripts/device.sh state | python3 -c 'import json,sys; s=json.load(sys.stdin); s=s.get("result",s); assert s["device"]["deviceTier"]=="mid"'
