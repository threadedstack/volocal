#!/usr/bin/env bash
# Context-size recovery: a context size the user chose that kills the app (before the model has answered) is reset to automatic
# at the next launch, with a notice; a size the model answered with stays.
# covers: Volocal/App/SettingsStore.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/Models/ModelSelector.swift Volocal/App/VolocalApp.swift Volocal/Models/ModelResolver.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/CTX/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/CTX"; mkdir -p "$EV"
D=scripts/device.sh
F=Qwen_Qwen3.5-2B-Q4_K_S.gguf
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
st() { $D state > "$EV/$1.json" 2>&1; }
# waits until the brain tab reports the model loaded at n_ctx $1 (state.ui.brain)
wait_loaded() {
  for _ in $(seq 1 90); do st ctx1-wait; python3 -I - "$EV/ctx1-wait.json" "$1" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
sys.exit(0 if r["nCtx"]==int(sys.argv[2]) and r["loadState"]=="ready" else 1)
PY
  done; echo "FAIL model never loaded at $1"; fail=1
}
relaunch() { $D terminate >/dev/null 2>&1; $D launch >/dev/null 2>&1; $D cmd wait_ready '{"timeout":150}' 170 >/dev/null; }

$D deploy > "$EV/ctx1-deploy.log" 2>&1
$D cmd wait_ready '{"timeout":150}' 170 >/dev/null
$D cmd set_setting "{\"key\":\"ctxByModelID.$F\",\"value\":null}" >/dev/null
$D cmd open_settings '{"tab":"brain"}' >/dev/null

# 1. a size is applied, the app is killed before the model has answered
$D cmd ui_set_text '{"id":"brain.nctx.value","text":"8192"}' >/dev/null
$D cmd ui_action '{"id":"brain.nctx.apply"}' 200 >/dev/null
wait_loaded 8192
st ctx1-marker
ck "$EV/ctx1-marker.json" "r['settings']['loadingOverride'] == {'modelID': '$F', 'value': 8192}" "the marker is on disk while the model runs at the user's size and has not answered"
relaunch
st ctx1-recovered
ck "$EV/ctx1-recovered.json" "r['settings']['ctxByModelID']['$F']['nCtx'] == 0 and r['settings']['recoveredOverride']['value'] == 8192" "after the kill the size is automatic again"
ck "$EV/ctx1-recovered.json" "r['model']['notice'].startswith('Context size 8192 was too large for this phone and was reset to automatic (') and r['ui']['brain']['nCtx'] == r['ui']['brain']['nCtxAuto'] != 8192" "the notice is shown and the model loaded at the automatic size"

# 2. a size the model answered with stays
$D cmd open_settings '{"tab":"brain"}' >/dev/null
$D cmd ui_set_text '{"id":"brain.nctx.value","text":"8192"}' >/dev/null
$D cmd ui_action '{"id":"brain.nctx.apply"}' 200 >/dev/null
wait_loaded 8192
$D cmd set_setting '{"key":"llm.mode","value":"localOnly"}' >/dev/null
$D cmd inject_transcript '{"text":"Say the word ready."}' >/dev/null
# the marker clears when the first reply ends
for _ in $(seq 1 90); do st ctx1-answered; python3 -I -c "import json,sys; d=json.load(open('$EV/ctx1-answered.json')); sys.exit(0 if d.get('result',d)['settings']['loadingOverride'] is None else 1)" && break; done
ck "$EV/ctx1-answered.json" "r['settings']['loadingOverride'] is None" "the marker is cleared after the first reply"
relaunch
st ctx1-kept
ck "$EV/ctx1-kept.json" "r['settings']['ctxByModelID']['$F']['nCtx'] == 8192 and r['settings']['recoveredOverride'] is None and r['ui']['brain']['nCtx'] == 8192" "a size the model answered with stays across a relaunch"
$D cmd set_setting "{\"key\":\"ctxByModelID.$F\",\"value\":null}" >/dev/null
exit $fail
