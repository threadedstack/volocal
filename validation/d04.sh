#!/usr/bin/env bash
# covers: Volocal/Models/LocalModelStore.swift Volocal/Models/ModelRecord.swift Volocal/Models/ModelFileStore.swift Volocal/Settings/ImportModelView.swift Volocal/Debug/HarnessCommandsModels.swift Volocal/Debug/HarnessCommandsCatalog.swift
# serial-audio
# (serial-audio only so this never overlaps another model-loading script: it hot-swaps the LLM.)
# D04 on-device: a real GGUF pushed into the app container is imported through the same code path as the Files picker
# (metadata from llama, params/ctx in the record), a text file renamed .gguf and a truncated GGUF are rejected, the imported model is
# made the active LLM and then deleted (unload, fall back to the default model, file gone from the container).
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/D04/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/D04; mkdir -p "$EV"
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
BUNDLE=com.threadedstack.volocal
FIX=build/fixtures/d04; mkdir -p "$FIX"
fail() { echo "FAIL: $*" >&2; exit 1; }
j() { python3 -I - "$1" "$2" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1])); r=doc.get("result"); err=doc.get("error","")
try: print(json.dumps(eval(sys.argv[2])))
except Exception as e: print("ERR %s: ok=%s error=%s" % (type(e).__name__, doc.get("ok"), doc.get("error")))
PY
}
expect() { local v; v=$(j "$1" "$2"); [ "$v" = "true" ] || fail "$3 ($2 => $v in $1)"; echo "ok: $3"; }
c() { local out="$EV/$1"; shift; $D cmd "$@" > "$out" || true; }

# Fixtures: a real 1 MB llama GGUF (ggml-org tinyllamas), a text file renamed .gguf, and the real file cut in half.
[ -s "$FIX/stories260K.gguf" ] || curl -fsSL -o "$FIX/stories260K.gguf" https://huggingface.co/ggml-org/models/resolve/main/tinyllamas/stories260K.gguf
[ "$(head -c 4 "$FIX/stories260K.gguf")" = "GGUF" ] || fail "fixture is not a GGUF"
echo "This is a plain text file that someone renamed to .gguf. It is not a model." > "$FIX/fake.gguf"
head -c 600000 "$FIX/stories260K.gguf" > "$FIX/truncated.gguf"
REAL_SIZE=$(stat -f %z "$FIX/stories260K.gguf")

$D deploy > "$EV/D04-deploy.log" 2>&1
c 00-ready.json wait_ready '{"timeout":240}' 260
expect "$EV/00-ready.json" 'r["ready"]' "pipeline ready on the default model"
DEFAULT=$(python3 -I -c 'import json;print(json.load(open("Volocal/Resources/model-catalog.json"))["defaultID"].split("/")[-1])')

for f in stories260K fake truncated; do $D push "$FIX/$f.gguf" "Documents/incoming/$f.gguf" > /dev/null || fail "push $f"; done

# --- import: real GGUF -> record with metadata; garbage -> rejected, nothing left behind
c 01-import-real.json import_model '{"path":"Documents/incoming/stories260K.gguf"}' 60
expect "$EV/01-import-real.json" 'r["origin"]=="local" and r["relativePath"]=="local/stories260K.gguf" and r["sizeBytes"]=='$REAL_SIZE' and r["meta"]["arch"]=="llama" and r["params"]>100000 and r["meta"]["nCtxTrain"]>0 and len(r["sha256"])==64' "imported: record carries arch, params, n_ctx_train, sha256, exact size"
c 02-import-fake.json import_model '{"path":"Documents/incoming/fake.gguf"}' 60
expect "$EV/02-import-fake.json" '"not a GGUF" in doc["error"]' "text file renamed .gguf -> error 'not a GGUF'"
c 03-import-truncated.json import_model '{"path":"Documents/incoming/truncated.gguf"}' 60
expect "$EV/03-import-truncated.json" 'doc["error"].startswith("invalid GGUF")' "truncated GGUF rejected by the validator before llama"
c 04-import-missing.json import_model '{"path":"Documents/incoming/nope.gguf"}' 60
expect "$EV/04-import-missing.json" 'doc["ok"] is False' "missing file -> error"

c 05-list.json list_models '{"meta":true}'
expect "$EV/05-list.json" 'any(m["id"]=="local/stories260K.gguf" and m["meta"]["arch"]=="llama" for m in r["local"]["models"]) and not any("fake" in m["id"] or "truncated" in m["id"] for m in r["local"]["models"])' "list_models shows the import (with metadata) and none of the rejects"
expect "$EV/05-list.json" 'r["local"]["totalBytes"] >= '$REAL_SIZE' and any(m["origin"]=="preset" for m in r["local"]["models"])' "storage total counts models; the default is a preset record"
xcrun devicectl device info files --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" --subdirectory "Documents/models/local" > "$EV/D04-files-after-import.txt" 2>&1 || true
grep -q "stories260K.gguf" "$EV/D04-files-after-import.txt" || fail "devicectl listing lacks the imported file"
grep -Eq "fake|truncated|importing" "$EV/D04-files-after-import.txt" && fail "a rejected import left a file behind"

# --- make it the active LLM, then delete it: unload, fall back to the default model, file gone
c 06-swap.json llm_swap '{"models":["models/local/stories260K.gguf"]}' 120
expect "$EV/06-swap.json" 'r["steps"][0]["arch"]=="llama" and r["liveContexts"]==1' "imported model loaded as the active LLM"
c 07-delete.json delete_model '{"id":"local/stories260K.gguf"}' 120
expect "$EV/07-delete.json" 'r["wasActive"] and r["fellBackTo"]=="'$DEFAULT'" and r["activeAfter"]=="'$DEFAULT'" and r["freedBytes"]=='$REAL_SIZE'' "deleting the active model unloaded it and fell back to the default model"
c 08-list-after.json list_models '{}'
expect "$EV/08-list-after.json" 'not any("stories260K" in m["id"] for m in r["local"]["models"])' "list_models omits the deleted model"
c 09-ready.json wait_ready '{"timeout":60}' 80
expect "$EV/09-ready.json" 'r["ready"]' "pipeline ready on the default model after the delete"
xcrun devicectl device info files --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" --subdirectory "Documents/models/local" > "$EV/D04-files-after-delete.txt" 2>&1 || true
grep -q "stories260K" "$EV/D04-files-after-delete.txt" && fail "deleted model still in the container"
echo "ok: devicectl listing shows the file gone"

$D logpull d04-logs > /dev/null
grep -rh '\[models\]' build/evidence/d04-logs | sort -n > "$EV/D04-log.txt"
for pat in "imported size=$REAL_SIZE arch=llama" "deleted id=local/stories260K.gguf freed=$REAL_SIZE active=true fallback=$DEFAULT"; do
  grep -Fq "$pat" "$EV/D04-log.txt" || fail "log lacks: $pat"
done
echo "ok: [models] log lines present"
echo "D04 VALIDATION PASSED"
