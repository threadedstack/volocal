#!/usr/bin/env bash
# covers: Volocal/Models/ModelDownloader.swift Volocal/Models/LocalModelStore.swift Volocal/Models/ModelRecord.swift Volocal/Models/ModelCatalog.swift Volocal/Models/HFModels.swift Volocal/Resources/model-catalog.json Volocal/Debug/HarnessCommandsCatalog.swift Volocal/Debug/HarnessCommandsDownload.swift
# target: sim
# (sim: needs only the network and storage, no model, audio or phone hardware.)
# V01: the default model's vision projector (mmproj-Qwen_Qwen3.5-2B-f16.gguf, 668 MB) really downloads from Hugging Face through
# ModelDownloader with its sha256 verified, next to the model, and `list_models` then reports the default model as visionCapable
# with projectorStatus downloaded. A fresh download chains the projector after the model; an existing model gets the projector by
# an explicit download. Evidence -> docs/ai/evidence/V01/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/V01; mkdir -p "$EV"
REPO=bartowski/Qwen_Qwen3.5-2B-GGUF
PROJ=mmproj-Qwen_Qwen3.5-2B-f16.gguf
PID="$REPO/$PROJ"
SIZE=668227136
SHA=044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36
fail() { echo "FAIL: $*" >&2; exit 1; }
j() { python3 -I - "$1" "$2" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1])); r=doc.get("result")
try: print(json.dumps(eval(sys.argv[2])))
except Exception as e: print("ERR %s: ok=%s error=%s" % (type(e).__name__, doc.get("ok"), doc.get("error")))
PY
}
expect() { local v; v=$(j "$1" "$2"); [ "$v" = "true" ] || fail "$3 ($2 => $v in $1)"; echo "ok: $3"; }
c() { local out="$EV/$1"; shift; $D cmd "$@" > "$out" || true; }

$D deploy > "$EV/V01-deploy.log" 2>&1 || fail "deploy"
c V01-models-before.json list_models '{}'
HAVE_MODEL=$(j "$EV/V01-models-before.json" 'any(m["relativePath"].startswith("hf/'$REPO'/Qwen_Qwen3.5-2B-Q4_K_") for m in r["local"]["models"])')

if [ "$HAVE_MODEL" != "true" ]; then
  # Fresh container: the model download chains its projector (catalog pairing), nothing else asked for it.
  $D cmd download_model "{\"id\":\"$REPO/Qwen_Qwen3.5-2B-Q4_K_S.gguf\"}" > "$EV/V01-model-start.json" || true
  expect "$EV/V01-model-start.json" 'r["state"] in ("queued","preflight","downloading","done")' "model download queued"
  c V01-model-done.json wait_download "{\"id\":\"$REPO/Qwen_Qwen3.5-2B-Q4_K_S.gguf\",\"timeout\":560}" 580
  expect "$EV/V01-model-done.json" 'r["state"]=="done"' "model downloaded"
  # the projector row appears when the model is done
  for _ in $(seq 1 100); do
    $D cmd scan_models '{}' > "$EV/V01-probe.json" 2>/dev/null || true
    [ "$(j "$EV/V01-probe.json" 'any(d["id"]=="'$PID'" for d in r["downloads"])' 2>/dev/null)" = "true" ] && break
    sleep 0.3
  done
  rm -f "$EV/V01-probe.json"
  c V01-projector.json wait_download "{\"id\":\"$PID\",\"timeout\":560}" 580
else
  c V01-projector-start.json download_model "{\"repo\":\"$REPO\",\"file\":\"$PROJ\",\"fresh\":true}"
  expect "$EV/V01-projector-start.json" 'r["id"]=="'$PID'" and r["total"]=='$SIZE "projector download queued (fresh)"
  c V01-projector.json wait_download "{\"id\":\"$PID\",\"timeout\":560}" 580
fi
expect "$EV/V01-projector.json" 'r["state"]=="done" and r["bytes"]=='$SIZE "projector downloaded, $SIZE bytes"

# the file is on disk next to the model with the exact size
c V01-scan.json scan_models '{}'
expect "$EV/V01-scan.json" 'any(f["path"]=="hf/'$PID'" and f["bytes"]=='$SIZE' and not f["partial"] for f in r["files"])' "projector file beside the model, exact size"

# sha256 verified by the downloader (log), and independently
$D logpull V01-logs > /dev/null 2>&1 || true
LOGS=build/evidence/V01-logs
if grep -rhE "verify gguf=ok size=ok sha256=ok id=$PID" "$LOGS" > "$EV/V01-dl.log" 2>&1; then echo "ok: [dl] verify sha256=ok id=$PID"; else fail "no sha256=ok log line for $PID"; fi
grep -rhE "done .*bytes=$SIZE" "$LOGS" >> "$EV/V01-dl.log" || true
if [ "${VOLOCAL_TARGET:-device}" = "sim" ]; then   # the Simulator's container is a plain folder: hash the file itself
  $D pull "Documents/models/hf/$PID" build/v01-projector.gguf > /dev/null || fail "pull projector"
  [ "$(shasum -a 256 build/v01-projector.gguf | cut -d' ' -f1)" = "$SHA" ] || fail "projector sha256 differs from the pinned $SHA"
  echo "ok: independent sha256 of the file on disk == $SHA"; rm -f build/v01-projector.gguf
fi

# list_models: the default model is vision capable and its projector downloaded; the projector is not a model
c V01-models.json list_models '{}'
expect "$EV/V01-models.json" 'any(m["relativePath"].startswith("hf/'$REPO'/Qwen_Qwen3.5-2B-Q4_K_") and m["visionCapable"]==True and m["projectorStatus"]=="downloaded" and m["mmprojRelativePath"]=="hf/'$PID'" for m in r["local"]["models"])' "list_models: visionCapable:true, projectorStatus:downloaded"
expect "$EV/V01-models.json" 'not any(m["relativePath"].endswith("'$PROJ'") for m in r["local"]["models"])' "the projector is not listed as a model"
echo "PASS V01"
