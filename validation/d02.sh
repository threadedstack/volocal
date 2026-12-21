#!/usr/bin/env bash
# covers: Volocal/Models/HFClient.swift Volocal/Models/HFModels.swift Volocal/Debug/HarnessCommandsHF.swift
# D02 on-device: the real HuggingFace API through the app: search returns 5 GGUF repos with byte sizes, the tree of the
# default model repo lists selectable GGUFs with size+sha256, shards and mmproj excluded, and the log shows GET timings.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/D02; mkdir -p "$EV"
scripts/device.sh deploy > "$EV/D02-deploy.log" 2>&1
scripts/device.sh cmd wait_ready '{"timeout":120}' 140 > /dev/null
scripts/device.sh cmd hf_search '{"q":"qwen3 gguf","limit":5}' 60 | tee "$EV/D02-search.json" | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d.get("result", d)
it = d["items"]; assert len(it) == 5, len(it)
for m in it:
    assert m["ggufTotalBytes"] and m["ggufTotalBytes"] > 1e6, m
    assert "gguf" in m["tags"], m
assert d["next"], "next-page link"
print("OK search", [m["id"] for m in it])
'
scripts/device.sh cmd hf_files '{"repo":"bartowski/Qwen_Qwen3.5-2B-GGUF"}' 60 | tee "$EV/D02-files.json" | python3 -c '
import json, sys
d = json.load(sys.stdin); d = d.get("result", d)
ms = d["models"]; assert len(ms) >= 5, len(ms)
k = [m for m in ms if m["path"] == "Qwen_Qwen3.5-2B-Q4_K_S.gguf"]
assert k and k[0]["sizeBytes"] > 1e9 and len(k[0]["sha256"]) == 64 and k[0]["quant"] == "Q4_K_S", k
assert all(m["selectable"] and not m["shard"] and not m["mmproj"] for m in ms)
assert any("mmproj" in e["path"].lower() for e in d["excluded"]), "mmproj not reported as excluded"
assert d["gguf"]["architecture"], d["gguf"]
print("OK files models=%d excluded=%d" % (len(ms), len(d["excluded"])))
'
LOG=$(scripts/device.sh logs d02)
grep -E '\[hf\] GET .* 200 [0-9]+ ms' "$LOG" | tail -5 | tee "$EV/D02-log.txt"
test -s "$EV/D02-log.txt" || { echo "no [hf] GET 200 log lines"; exit 1; }
