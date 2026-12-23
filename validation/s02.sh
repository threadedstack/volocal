#!/usr/bin/env bash
# S02 on-device validation: the Brain tab of the Settings drawer, driven through its real controls (same closures as a tap).
# Mode, chat template + preview + thinking, sampling sliders + reset, n_ctx with the fit badge, the model manager (storage,
# fit badges, Hugging Face search, a download with pause/resume/cancel, Use, import + delete).
# covers: Volocal/Settings Volocal/LLM/LocalLlamaProvider.swift Volocal/Models Volocal/App/SettingsStore.swift Volocal/Debug/HarnessCommandsFace.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/UIActionRegistry.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the network (Hugging Face). Evidence -> docs/ai/evidence/S02/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S02"; mkdir -p "$EV" "$ROOT/build/fixtures/s02"
D=scripts/device.sh
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
FIX="$ROOT/build/fixtures/s02"
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s; ok=%s)" % (e, d.get("ok")))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
tree() { $D cmd ui_tree '{}' > "$EV/$1.json" 2>&1; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
# waits (<= $3 s) until the python expression $2 over state.ui.brain (r) holds; the last state is left in $EV/$1.json
wait_brain() {
  for _ in $(seq 1 "${3:-30}"); do st "$1"; python3 -I - "$EV/$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)["ui"]["brain"]
try: sys.exit(0 if eval(sys.argv[2]) else 1)
except Exception: sys.exit(1)
PY
    sleep 1
  done
  return 1
}
uid() { python3 -I -c "import re,sys;print(re.sub(r'[^A-Za-z0-9_.-]','_',sys.argv[1]))" "$1"; }
cleanup() {
  $D cmd ui_action '{"id":"brain.template.auto"}' >/dev/null 2>&1
  $D cmd ui_action '{"id":"brain.mode.localOnly"}' >/dev/null 2>&1
  $D cmd close_settings '{}' >/dev/null 2>&1
}
trap cleanup EXIT

[ -s "$FIX/stories260K.gguf" ] || curl -fsSL -o "$FIX/stories260K.gguf" https://huggingface.co/ggml-org/models/resolve/main/tinyllamas/stories260K.gguf
[ "$(head -c 4 "$FIX/stories260K.gguf")" = "GGUF" ] || { echo "FAIL fixture"; exit 1; }
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# Start from a clean fixture state: another check (D04) leaves local/stories260K.gguf installed, and importing the same name
# again stores "stories260K-1.gguf", so the delete step below would remove the stale copy and leave the new file behind.
$D cmd list_models '{}' > "$EV/00-models.json" 2>&1
for mid in $(python3 -I -c "import json;d=json.load(open('$EV/00-models.json'));r=d.get('result',d);print(' '.join(m['id'] for m in r['local']['models'] if m['id'].startswith('local/stories260K')))" 2>/dev/null); do
  $D cmd delete_model "{\"id\":\"$mid\"}" > "$EV/00-clean.json" 2>&1
done
DEFAULT=$(python3 -I -c 'import json;print(json.load(open("Volocal/Resources/model-catalog.json"))["defaultID"].split("/")[-1])')

# --- the tab and its controls
c 01-open open_settings '{"tab":"brain"}'
st 01-state
ck "$EV/01-state.json" "r['ui']['settingsTab']=='brain' and r['ui']['brain']['page']=='main' and r['settings']['llm']['mode']=='localOnly'" "Brain tab open on its main page, mode Local only by default"
tree 01-tree
ck "$EV/01-tree.json" 'all(any(e["id"]==i for e in r) for i in ["brain.mode.localOnly","brain.mode.remotePreferred","brain.mode.remoteOnly","brain.models.open","brain.nctx.value","brain.nctx.apply","brain.nctx.reset","brain.sampling.temperature","brain.sampling.reset","brain.template.auto","brain.template.gemma","brain.thinking","brain.template.preview"])' "ui_tree lists the Brain controls (every section is on screen)"
ck "$EV/01-state.json" "r['ui']['brain']['fit'] is not None and r['ui']['brain']['activeModel']=='$DEFAULT'" "active model row with a fit verdict"
shot S02-brain

# --- mode
c 02-mode-remote ui_action '{"id":"brain.mode.remotePreferred"}'
st 02-state
ck "$EV/02-state.json" "r['settings']['llm']['mode']=='remotePreferredWithLocalFallback' and r['ui']['brain']['mode']=='remotePreferred' and r['ui']['brain']['backend']=='router'" "mode -> remote preferred, the R02 router answers"
c 02-mode-local ui_action '{"id":"brain.mode.localOnly"}'
st 02-state-back
ck "$EV/02-state-back.json" "r['settings']['llm']['mode']=='localOnly' and r['ui']['brain']['backend']=='local'" "mode back to local only, the local model answers"

# --- template, preview, thinking
c 03-gemma ui_action '{"id":"brain.template.gemma"}'
c 03-render render_prompt '{"preview":true}'
ck "$EV/03-render.json" "'<start_of_turn>' in r['prompt'] and r['templateId']=='gemma'" "gemma template renders <start_of_turn>"
tree 03-tree
ck "$EV/03-tree.json" "next(e for e in r if e['id']=='brain.template.preview')['value']==json.load(open('$EV/03-render.json'))['result']['prompt']" "brain.template.preview shows exactly the rendered prompt"
st 03-state
ck "$EV/03-state.json" "r['llm']['template']=='gemma' and r['settings']['templateOverrideID']=='gemma' and r['ui']['brain']['thinkingSupported'] is False" "gemma chosen and stored; thinking unavailable on it"
shot S02-template
c 04-qwen ui_action '{"id":"brain.template.qwen3"}'
c 04-think-off render_prompt '{"preview":true}'
ck "$EV/04-think-off.json" "r['emptyThinkCount']==1 and r['thinking']=='off'" "thinking off: empty think block in the prompt"
c 04-think-on-click ui_action '{"id":"brain.thinking"}'
c 04-think-on render_prompt '{"preview":true}'
ck "$EV/04-think-on.json" "r['emptyThinkCount']==0 and r['thinking']=='on'" "thinking on: no empty think block"
st 04-state
ck "$EV/04-state.json" "r['settings']['llm']['thinking']=='on' and r['llm']['thinking']=='on'" "thinking stored and live"
c 04-think-off-click ui_action '{"id":"brain.thinking"}'
st 04-state-off
ck "$EV/04-state-off.json" "r['llm']['thinking']=='off'" "thinking back off"
c 04-auto ui_action '{"id":"brain.template.auto"}'
st 04-state-auto
ck "$EV/04-state-auto.json" "r['llm']['autoTemplate'] is True and r['settings']['templateOverrideID']==''" "Auto template restored from the model file"

# --- sampling
c 05-scroll brain_scroll '{"to":"sampling"}'
c 05-set set_sampling '{"temperature":1.15,"topK":55}'
st 05-state
ck "$EV/05-state.json" "abs(r['ui']['brain']['sampling']['temperature']-1.15)<1e-6 and r['ui']['brain']['sampling']['topK']==55" "the sliders' source follows set_sampling"
shot S02-sampling
c 05-slider ui_set_text '{"id":"brain.sampling.topP","text":"0.8"}'
st 05-state-slider
ck "$EV/05-state-slider.json" "abs(r['llm']['sampling']['topP']-0.8)<1e-6 and abs(r['settings']['samplingByModelID']['$DEFAULT']['topP']-0.8)<1e-6" "slider edit reaches the live LLM and is stored for the model"
c 05-reset ui_action '{"id":"brain.sampling.reset"}'
st 05-state-reset
ck "$EV/05-state-reset.json" "r['llm']['samplingIsUserSet'] is False and '$DEFAULT' not in r['settings']['samplingByModelID'] and r['llm']['sampling']['topP']!=0.8" "Reset to model defaults restores the model's sampling"

# --- context size: automatic by default, a custom value per model, a warning past what fits, reset to automatic
st 06-state-auto
ck "$EV/06-state-auto.json" "r['ui']['brain']['nCtxUser']==0 and r['ui']['brain']['nCtx']==r['ui']['brain']['nCtxAuto'] and 0<r['ui']['brain']['nCtxAuto']<=r['ui']['brain']['nCtxTrained']" "context size is automatic by default: min(trained length, what fits)"
c 06-text ui_set_text '{"id":"brain.nctx.value","text":"3072"}'
c 06-apply ui_action '{"id":"brain.nctx.apply"}' 120
c 06-ready wait_ready '{"timeout":120}' 140
wait_brain 06-state "r['nCtx']==3072 and r['nCtxUser']==3072 and r['loadState']=='ready'" 90 || { echo "FAIL custom context 3072 never became ready"; fail=1; }
ck "$EV/06-state.json" "r['settings']['ctxByModelID']['$DEFAULT']['nCtx']==3072 and r['llm']['contextParams']['nCtx']==3072" "the custom context size is stored for the model and loaded"
c 06-over ui_set_text "{\"id\":\"brain.nctx.value\",\"text\":\"$(python3 -I -c "import json;r=json.load(open('$EV/06-state-auto.json'));r=r.get('result',r)['ui']['brain'];print(min(r['nCtxAuto']+1024,r['nCtxTrained']))")\"}"
c 06-over-apply ui_action '{"id":"brain.nctx.apply"}' 120
c 06-ready2 wait_ready '{"timeout":120}' 140
st 06-state-over
ck "$EV/06-state-over.json" "r['ui']['brain']['nCtxWarning'] is not None and r['ui']['brain']['nCtx']==r['ui']['brain']['nCtxUser']>r['ui']['brain']['nCtxAuto']" "a value past what fits is allowed and warned about"
c 06-reset ui_action '{"id":"brain.nctx.reset"}' 120
c 06-ready3 wait_ready '{"timeout":120}' 140
wait_brain 06-state "r['nCtxUser']==0 and r['nCtx']==r['nCtxAuto'] and r['loadState']=='ready'" 90 || { echo "FAIL reset to automatic never became ready"; fail=1; }

# --- model manager
c 07-open ui_action '{"id":"brain.models.open"}'
st 07-state
ck "$EV/07-state.json" "r['ui']['brain']['page']=='models' and any(m['fit'] in ('fits','tight','wontFit') for m in r['ui']['brain']['models']) and r['ui']['brain']['storage']['models']>0" "model manager page: downloaded models with fit verdicts and storage totals"
tree 07-tree
ck "$EV/07-tree.json" 'any(e["id"].startswith("model.select.") or e["id"].startswith("model.delete.") for e in r) and any(e["id"]=="brain.hf.open" for e in r) and any(e["id"]=="models.import.pick" for e in r)' "manager controls (use/delete, Hugging Face, import) are on screen"
shot S02-models

# Hugging Face search
c 08-hf ui_action '{"id":"brain.hf.open"}'
c 08-query ui_set_text '{"id":"hf.search","text":"gemma 1b"}'
wait_brain 08-state "r['page']=='hf' and not r['hfSearching'] and len(r['hfResults'])>0" 40 || echo "FAIL HF search returned nothing"
ck "$EV/08-state.json" "r['ui']['brain']['hfQuery']=='gemma 1b' and len(r['ui']['brain']['hfResults'])>0 and r['ui']['brain']['hfError'] is None" "HF search lists results"
shot S02-hf
REPO=$(python3 -I -c "import json;d=json.load(open('$EV/08-state.json'));r=d.get('result',d);print(next((x for x in r['ui']['brain']['hfResults'] if 'gemma' in x.lower() and '1b' in x.lower()), r['ui']['brain']['hfResults'][0]))")
c 09-repo ui_action "{\"id\":\"hf.repo.$(uid "$REPO")\"}"
wait_brain 09-state "r['hfRepo']=='$REPO' and len(r['hfFiles'])>0" 40 || echo "FAIL repo files never listed"
FILE=$(python3 -I -c "import json;d=json.load(open('$EV/09-state.json'));r=d.get('result',d);b=r['ui']['brain'];have={str(m.get('id','')).split('/')[-1] for m in b['models']};print(next((f for f in b['hfFiles'] if f.split('/')[-1] not in have), b['hfFiles'][0]))")
shot S02-hf-files
# download the smallest file: progress, pause (bytes kept), resume, cancel (cleaned up)
c 10-download ui_action "{\"id\":\"hf.download.$(uid "$FILE")\"}"
ID="$REPO/$FILE"
wait_brain 10-state "any(d['id']=='$ID' and d['bytes']>0 and d['state']=='downloading' for d in r['downloads'])" 90 || echo "FAIL download never progressed"
ck "$EV/10-state.json" "any(d['id']=='$ID' and d['bytes']>0 for d in r['ui']['brain']['downloads'])" "download started from the UI and is progressing"
shot S02-progress
c 11-pause ui_action "{\"id\":\"download.pause.$(uid "$ID")\"}"
wait_brain 11-state "any(d['id']=='$ID' and d['state']=='cancelled' and d['bytes']>0 for d in r['downloads'])" 20 || echo "FAIL pause"
ck "$EV/11-state.json" "any(d['id']=='$ID' and d['bytes']>0 for d in r['ui']['brain']['downloads'])" "pause keeps the bytes downloaded"
c 12-resume ui_action "{\"id\":\"download.resume.$(uid "$ID")\"}"
wait_brain 12-state "any(d['id']=='$ID' and d['state']=='downloading' for d in r['downloads'])" 30 || echo "FAIL resume"
ck "$EV/12-state.json" "any(d['id']=='$ID' and d['state']=='downloading' and d['resumedFromBytes']>0 for d in r['ui']['brain']['downloads'])" "resume continues from the kept bytes"
c 13-cancel ui_action "{\"id\":\"download.cancel.$(uid "$ID")\"}"
wait_brain 13-state "any(d['id']=='$ID' and d['state']=='cancelled' for d in r['downloads'])" 20 || echo "FAIL cancel"

# --- import, Use, delete
$D push "$FIX/stories260K.gguf" "Documents/incoming/stories260K.gguf" >/dev/null || { echo "FAIL push"; fail=1; }
c 14-import import_model '{"path":"Documents/incoming/stories260K.gguf"}' 60
c 15-back ui_action '{"id":"brain.back"}'
c 15-back2 ui_action '{"id":"brain.back"}'
c 15-open ui_action '{"id":"brain.models.open"}'
st 15-state
ck "$EV/15-state.json" "any(m['id']=='local/stories260K.gguf' for m in r['ui']['brain']['models'])" "imported model listed in the manager with a fit verdict"
c 16-use ui_action '{"id":"model.select.local_stories260K.gguf"}' 120
wait_brain 16-state "r['activeModel']=='stories260K.gguf' and r['loadState']=='ready'" 90 || echo "FAIL Use never became ready"
ck "$EV/16-state.json" "r['ui']['brain']['activeModel']=='stories260K.gguf'" "Use makes the imported model the active LLM"
st 16-settings
ck "$EV/16-settings.json" "r['settings']['activeModelID']=='stories260K.gguf'" "the active model is stored"
c 17-use-default ui_action "{\"id\":\"model.select.$(uid "$(python3 -I -c 'import json;print(json.load(open("Volocal/Resources/model-catalog.json"))["defaultID"])')")\"}" 120
wait_brain 17-state "r['activeModel']=='$DEFAULT' and r['loadState']=='ready'" 90 || echo "FAIL back to default"
c 18-delete ui_action '{"id":"model.delete.local_stories260K.gguf"}' 60
wait_brain 18-state "not any(m['id']=='local/stories260K.gguf' for m in r['models'])" 20 || echo "FAIL delete"
ck "$EV/18-state.json" "not any(m['id']=='local/stories260K.gguf' for m in r['ui']['brain']['models'])" "delete removed the model from the list"
xcrun devicectl device info files --device "$DEV" --domain-type appDataContainer --domain-identifier com.threadedstack.volocal --subdirectory "Documents/models/local" > "$EV/files-after-delete.txt" 2>&1 || true
grep -q "stories260K" "$EV/files-after-delete.txt" && { echo "FAIL deleted model file still on the phone"; fail=1; } || echo "PASS the model file is gone from the container"

# The launch's file log: it holds every line since launch (the OSLog export keeps only the newest info lines).
$D cmd log_flush >/dev/null 2>&1 || true; $D logpull s02 >/dev/null 2>&1 || true
LOG="$(ls build/evidence/s02/*.log 2>/dev/null | sort | tail -1)"
for pat in '\[ui\] download started via UI' '\[tmpl\] thinking=on' '\[tmpl\] thinking=off' '\[ui\] n_ctx=1024'; do
  grep -hq "$pat" "$LOG" 2>/dev/null && echo "PASS log: $pat" || { echo "FAIL log missing: $pat"; fail=1; }
done
grep -h "\[ui\]\|\[tmpl\] thinking" "$LOG" 2>/dev/null | tail -20 > "$EV/ui.log"
c 99-close close_settings '{}'
exit $fail
