#!/usr/bin/env bash
# D06 on-device validation: active model selection and hot swap. Memory gate rejects a model whose configured n_ctx cannot fit
# (wontFit, nothing unloaded); select gemma loads it (one LLM resident, history kept); a back-to-back sequence is last-one-wins
# (superseded logged); the selection persists across a relaunch; a SIGKILL mid-load relaunches and the SAME (trusted) model loads;
# an untrusted model whose sentinel says it died loading is marked bad at boot and the app falls back, and select refuses it.
# covers: Volocal/Models/ModelSelector.swift Volocal/Models/UnifiedModelManager.swift Volocal/LLM/LLMManager.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/ModelSentinel.swift Volocal/App/VolocalApp.swift Volocal/App/ModelLoadingView.swift Volocal/App/DrawerOverlay.swift Volocal/Debug/HarnessCommandsModels.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/D06/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/D06"; mkdir -p "$EV"
D=scripts/device.sh
GEMMA="gemma-3-1b-it-Q4_K_M.gguf"
LFM="LFM2.5-1.2B-Instruct-Q4_K_M.gguf"    # not in the catalog: an untrusted file
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
fail=0
# Whatever happens, leave the default model active so a failure here cannot leak into other checks.
restore_default() { $D cmd set_setting "{\"key\":\"ctxByModelID.$GEMMA\",\"value\":null}" >/dev/null 2>&1; $D ensure >/dev/null 2>&1; $D cmd select_model "{\"id\":\"$DEF\"}" 240 >/dev/null 2>&1; }
trap restore_default EXIT
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
relaunch() { $D terminate >/dev/null 2>&1; sleep 2; $D launch >/dev/null 2>&1; c "$1" wait_ready '{"timeout":240}' 260; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-reset sentinel_clear '{}'
for m in gemma3-1b lfm25-1.2b; do
  f=$([ $m = gemma3-1b ] && echo "$GEMMA" || echo "$LFM")
  $D cmd list_dev_models | grep -q "$f" || scripts/fetch-dev-models.sh $m > "$EV/fetch-$m.txt" 2>&1
done
# Start from the default model.
c 01-default select_model "{\"id\":\"$DEF\"}" 240
st 01-state
ck "$EV/01-state.json" "r['llm']['loadedModel']=='$DEF' and r['model']['activeModelID']=='$DEF'" "baseline: default model active and persisted"

# 1. Memory gate: gemma at its own configured n_ctx 32768 with n_batch/n_ubatch 4096 (a 4 GB logit reserve at a 262k vocab) cannot fit next to STT+TTS -> rejected, the resident model untouched.
c 02-ctx set_setting "{\"key\":\"ctxByModelID.$GEMMA\",\"value\":{\"nCtx\":32768,\"nBatch\":4096,\"nUBatch\":4096}}"
c 02-dry select_model "{\"id\":\"$GEMMA\",\"dryRun\":true}"
ck "$EV/02-dry.json" 'r["fit"]=="wontFit" and r["nCtx"]==32768' "dry-run gate: gemma at n_ctx 32768 is wontFit on this device"
c 02-reject select_model "{\"id\":\"$GEMMA\"}"
ck "$EV/02-reject.json" 'r["error"]=="wontFit" and r["outcome"]=="rejected" and r["loaded"]=="'"$DEF"'"' "select of a wontFit model is rejected, default stays loaded"
c 02-ctx-reset set_setting "{\"key\":\"ctxByModelID.$GEMMA\",\"value\":null}"
c 02-notdl select_model '{"id":"does-not-exist.gguf"}'
ck "$EV/02-notdl.json" 'r["error"]=="notDownloaded"' "select of a model that is not on disk is rejected"

# 2. Hot swap to gemma: one LLM resident, history survives.
c 03-chat0 inject_transcript '{"text":"My name is Dana."}'; c 03-wait0 wait_turn '{"timeout":90}' 100
c 03-select select_model "{\"id\":\"$GEMMA\"}" 240
ck "$EV/03-select.json" 'r["outcome"]=="selected" and r["loaded"]=="'"$GEMMA"'" and r["residentCount"]==1 and r["peakResidentCount"]<=1' "select gemma: loaded, exactly one LLM resident"
c 03-mem memory '{}'; ck "$EV/03-mem.json" 'r["llm"]["loaded"]' "memory after the swap: LLM resident"
c 03-chat inject_transcript '{"text":"Which model are you?"}'; c 03-wait wait_turn '{"timeout":90}' 100
st 03-state
ck "$EV/03-state.json" "r['model']['activeModelID']=='$GEMMA' and r['model']['loadState']=='ready:$GEMMA' and len(r['pipeline']['history'])>=4 and r['pipeline']['lastAssistant']!=''" "state after swap: gemma ready and persisted, history kept, gemma replied"

# 3. Last one wins: default then gemma back to back.
c 04-race select_model "{\"sequence\":[\"$DEF\",\"$GEMMA\"],\"gapMs\":60}" 240
ck "$EV/04-race.json" 'r["outcomes"][0]["outcome"] in ("superseded","selected") and r["outcomes"][1]["outcome"] in ("selected","already") and r["loaded"]=="'"$GEMMA"'" and r["peakResidentCount"]<=1' "rapid default -> gemma ends on gemma, never two resident"
c 04-race2 select_model "{\"sequence\":[\"$DEF\",\"$GEMMA\",\"$DEF\"],\"gapMs\":40}" 240
ck "$EV/04-race2.json" 'r["outcomes"][-1]["outcome"]=="selected" and r["loaded"]=="'"$DEF"'" and r["supersededCount"]>=1 and r["peakResidentCount"]<=1' "default, gemma, default in 80 ms ends on default with a superseded request"
c 04-back select_model "{\"id\":\"$GEMMA\"}" 240
ck "$EV/04-back.json" 'r["outcome"]=="selected" and r["loaded"]=="'"$GEMMA"'"' "back to gemma"

# 4. Persisted selection survives a relaunch.
relaunch 05-ready
st 05-state
ck "$EV/05-state.json" "r['llm']['loadedModel']=='$GEMMA' and r['model']['activeModelID']=='$GEMMA'" "relaunch boots the persisted model (gemma)"

# 5. SIGKILL in the middle of a load: the same trusted model loads after the relaunch (smaller context retry).
c 06-kill kill_app_mid_load "{\"id\":\"$GEMMA\",\"afterMs\":500}"
sleep 4
relaunch 06-ready
st 06-state
ck "$EV/06-state.json" "r['llm']['loadedModel']=='$GEMMA' and r['llm']['isModelLoaded'] and r['settings']['staleSentinelAtLaunch']['modelID']=='$GEMMA'" "after kill mid-load the same model loads; the stale sentinel was seen"
c 06-chat inject_transcript '{"text":"Say the word ready."}'; c 06-wait wait_turn '{"timeout":90}' 100
st 06-state2
ck "$EV/06-state2.json" 'r["model"]["settingsSentinel"]=={}' "the loading sentinel is cleared after the successful load"

# 6. An untrusted model that died loading (sentinel says twice already) is marked bad at boot; the app falls back and select refuses it.
c 07-select-lfm select_model "{\"id\":\"$LFM\"}" 240
ck "$EV/07-select-lfm.json" 'r["outcome"]=="selected"' "untrusted lfm2 file loads normally the first time"
c 07-sentinel settings_sentinel "{\"op\":\"begin\",\"modelID\":\"$LFM\",\"staleLaunches\":2}"
relaunch 07-ready
st 07-state
ck "$EV/07-state.json" "r['llm']['loadedModel']!='$LFM' and r['llm']['isModelLoaded'] and '$LFM' in r['model']['sentinel']['bad']" "boot marks the crashing untrusted model bad and loads another"
c 07-reject select_model "{\"id\":\"$LFM\"}"
ck "$EV/07-reject.json" 'r["error"]=="badModel"' "select refuses the model marked bad"
c 07-clear sentinel_clear '{}'
c 07-open-drawer ui_action '{"id":"face.toggleDrawer"}'; sleep 1
$D shot D06-drawer > /dev/null && cp build/evidence/D06-drawer.png "$EV/D06-drawer.png"

$D logpull d06 >/dev/null 2>&1
grep -hE "\[model\] (select|load|unload|boot|retry)|\[sentinel\]|\[tmpl\] auto|\[llm.load\]" build/evidence/d06/*.log > "$EV/D06-log-excerpt.txt" 2>/dev/null
grep -q "\[model\] select superseded" "$EV/D06-log-excerpt.txt" && echo "PASS log: [model] select superseded" || { echo "FAIL log: no select superseded"; fail=1; }
grep -q "\[tmpl\] auto id=gguf source=llama_chat_apply known=gemma" "$EV/D06-log-excerpt.txt" && echo "PASS log: gemma template chosen" || { echo "FAIL log: no gemma template"; fail=1; }
grep -qE "\[model\] unload id=.* freed_mb=" "$EV/D06-log-excerpt.txt" && echo "PASS log: unload freed_mb" || { echo "FAIL log: no unload"; fail=1; }
grep -qE "\[llm.load\] previous launch died loading this model" "$EV/D06-log-excerpt.txt" && echo "PASS log: crash-loop retry with a smaller context" || { echo "FAIL log: no crash-loop retry"; fail=1; }
grep -qE "\[model\] boot .*badMarked=$LFM" "$EV/D06-log-excerpt.txt" && echo "PASS log: boot marked the untrusted model bad" || { echo "FAIL log: no bad mark at boot"; fail=1; }
exit $fail
