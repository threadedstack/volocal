#!/usr/bin/env bash
# covers: Volocal/Models/MemoryBudget.swift Volocal/Models/MemoryEstimator.swift Volocal/Models/MemoryPressure.swift Volocal/Models/ModelGeometry.swift Volocal/Models/ModelResolver.swift Volocal/Debug/HarnessCommandsMemory.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/Resources/model-catalog.json
# serial-audio
# D05 on-device: memory report (STT/TTS/LLM deltas, ceiling, fit per catalog model), estimator within 15% of the measured
# llama_init_from_model growth, footprint under the ceiling after 5 turns, unload on a real backgrounding (devicectl launches
# Preferences) and reload <= 3 s on return, memory-warning n_ctx step-down on the next load. Needs the device lock
# (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/D05/.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
D=scripts/device.sh
EV=docs/ai/evidence/D05; mkdir -p "$EV"
DEVICE="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
fail() { echo "FAIL: $*" >&2; exit 1; }
# expect <file> <python expr over r (= result)> <description>
expect() { python3 -I - "$1" "$2" "$3" <<'PY' || fail "$3 ($2 in $1)"
import json,sys
doc=json.load(open(sys.argv[1])); r=doc.get("result")
assert eval(sys.argv[2]), doc
print("ok:", sys.argv[3])
PY
}

$D deploy > "$EV/deploy.log" 2>&1
$D cmd wait_ready '{"timeout":150}' 170 > "$EV/00-ready.json"
$D cmd lifecycle_probe '{"op":"clear_cap"}' > /dev/null

# --- idle report with STT + TTS + LLM loaded; the catalog is estimated without loading anything
$D cmd memory '{"probe":"all-catalog"}' > "$EV/D05-memory-idle.json"
expect "$EV/D05-memory-idle.json" 'r["entitled"] and r["ceilingMB"]>2600 and r["perComponent"]["stt"]>0 and r["perComponent"]["tts"]>0 and r["llm"]["loaded"]' "idle: entitled build, ceiling measured, STT+TTS+LLM resident"
expect "$EV/D05-memory-idle.json" 'len(r["fit"])>=7 and set(r["fit"].values())<={"fits","tight","wontFit"} and r["fit"]["bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_S.gguf"] in ("fits","tight")' "fit class for every catalog model; the shipped default is loadable"
expect "$EV/D05-memory-idle.json" 'abs(r["llm"]["estimate"]["errorPercent"])<=15 and r["llm"]["estimate"]["source"]=="anchored"' "estimator within 15% of the measured llama_init_from_model growth"

# --- 5 turns, then the footprint must still be under the ceiling
$D cmd reset_chat > /dev/null
for p in "Tell me a fun fact about octopuses." "What is two plus two?" "Describe a sunset in one sentence." "Say hello to my friend." "Name a color."; do
  $D cmd inject_transcript "{\"text\":\"$p\"}" > /dev/null
  $D cmd wait_turn '{"timeout":90}' 100 > /dev/null || fail "turn did not finish: $p"
done
$D cmd memory '{"peak":true,"seconds":1}' > "$EV/D05-memory-after-5-turns.json"
expect "$EV/D05-memory-after-5-turns.json" 'r["footprintMB"]<r["ceilingMB"] and r["windowPeakMB"]<r["ceilingMB"] and r["llm"]["loaded"]' "after 5 turns: footprint and peak below the ceiling"
expect "$EV/D05-memory-after-5-turns.json" 'r["llmCheckpointMB"]>=0' "checkpoint bytes are reported in the budget"

# --- real backgrounding: devicectl brings Preferences to the front, then our app back
xcrun devicectl device process launch --device "$DEVICE" --quiet com.apple.Preferences > /dev/null 2>&1 || fail "could not launch Preferences"
sleep 4
xcrun devicectl device process launch --device "$DEVICE" --quiet com.threadedstack.volocal > /dev/null 2>&1 || fail "could not return to the app"
$D cmd wait_ready '{"timeout":60}' 80 > /dev/null
$D cmd memory > "$EV/D05-memory-after-background.json"
expect "$EV/D05-memory-after-background.json" 'r["lifecycle"]["backgroundUnloads"]>=1 and r["lifecycle"]["reloadCount"]>=1 and r["llm"]["loaded"] and not r["lifecycle"]["parked"]' "real background: model unloaded, reloaded on return"
expect "$EV/D05-memory-after-background.json" 'r["lifecycle"]["lastReloadMs"]<=r["lifecycle"]["reloadBudgetMs"]' "reload on return within 3 s"
$D cmd inject_transcript '{"text":"Say the word ready."}' > /dev/null
$D cmd wait_turn '{"timeout":90}' 100 > "$EV/turn-after-reload.json" || fail "no reply after reload"
$D logpull d05 > /dev/null 2>&1 || true
grep -hE "\[mem\] (background unload|warning|est=)|\[llm.local\] reload|\[mem\] n_ctx|decodeFailed" build/evidence/d05/*.log > "$EV/D05-log-excerpt.txt" || true
grep -q "background unload settled" "$EV/D05-log-excerpt.txt" || fail "no background unload in the log"
grep -q "decodeFailed" "$EV/D05-log-excerpt.txt" && fail "decodeFailed in the log"

# --- memory warning: caches dropped, nothing unloaded, the NEXT load runs at the stepped-down n_ctx
$D cmd lifecycle_probe '{"op":"warning"}' > "$EV/D05-warning.json"
expect "$EV/D05-warning.json" 'r["memoryWarnings"]>=1 and r["nCtxCap"]==1024 and r["modelLoaded"]' "memory warning: model stays loaded, n_ctx cap 1024 for the next load"
$D cmd lifecycle_probe '{"op":"background"}' > /dev/null
$D cmd lifecycle_probe '{"op":"foreground"}' > "$EV/D05-reload-capped.json"
$D cmd memory > "$EV/D05-memory-capped.json"
expect "$EV/D05-memory-capped.json" 'r["llm"]["nCtx"]==1024 and r["llm"]["loaded"] and r["lifecycle"]["lastReloadMs"]<=r["lifecycle"]["reloadBudgetMs"]' "reload after the warning runs at n_ctx 1024 within the budget"
$D cmd lifecycle_probe '{"op":"clear_cap"}' > /dev/null
$D cmd lifecycle_probe '{"op":"background"}' > /dev/null
$D cmd lifecycle_probe '{"op":"foreground"}' > /dev/null
$D cmd memory > "$EV/D05-memory-restored.json"
expect "$EV/D05-memory-restored.json" 'r["llm"]["nCtx"]==2048 and r["llm"]["loaded"]' "cap cleared: n_ctx back to 2048"
echo "D05 OK"
