#!/usr/bin/env bash
# Puts the catalog models C01 needs on the phone through the app's own download path (the model manager's Hugging Face download,
# `download_model`, with the app's own free-space preflight). Preparation, not validation: it runs OUTSIDE the 600 s checks.
#   scripts/c01-prepare.sh --status               free space, and for each catalog model: size, on the phone or not, downloaded by this step or not
#   scripts/c01-prepare.sh <key> [<key> ...]      downloads each missing model, one at a time, smallest first, only while it fits
#   scripts/c01-prepare.sh --missing              the same for every model that is not on the phone
#   scripts/c01-prepare.sh --delete <key> ...     deletes ONLY files this step downloaded (ledger build/c01-downloaded.txt), via the app's delete
# Needs the device lock (VOLOCAL_LOCK_OWNER). Never deletes a file that was on the phone before.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
LEDGER="$ROOT/build/c01-downloaded.txt"; mkdir -p "$ROOT/build"; touch "$LEDGER"
GB=1073741824
cmdj() { $D cmd "$@" 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(json.dumps(d.get('result',d)))"; }
status() {
  python3 -I - "$(cmdj ctx_models '{}')" "$(cmdj disk_free '{}')" "$LEDGER" <<'PY'
import json,sys
models=json.loads(sys.argv[1])["models"]; disk=json.loads(sys.argv[2]); led=open(sys.argv[3]).read().split()
cat={ (e["model"]+"-"+e["quant"]).lower(): e for e in json.load(open("Volocal/Resources/model-catalog.json"))["entries"]}
print("phone free space: %.2f GB of %.2f GB" % (disk["freeBytes"]/2**30, disk["totalBytes"]/2**30))
by={m["file"]:m for m in models}
for k,e in cat.items():
    m=by.get(e["hfFilename"],{})
    print("%-24s %5.2f GB  %-12s %s" % (k, e["sizeBytes"]/2**30, "on the phone" if m.get("installed") else "MISSING", "(downloaded by this step)" if e["hfFilename"] in led else ""))
PY
}
case "${1:-}" in
  --status|"") status; exit 0 ;;
  --delete)
    shift
    for k in "$@"; do
      read -r FILE _ < <(python3 -I scripts/c01-model.py "$k") || exit 2
      grep -qx "$FILE" "$LEDGER" || { echo "skip $k: not downloaded by this step"; continue; }
      id="$(python3 -I -c "import json;e=[e for e in json.load(open('Volocal/Resources/model-catalog.json'))['entries'] if e['hfFilename']=='$FILE'][0];print(e['hfRepo']+'/'+e['hfFilename'])")"
      echo "delete $k: $(cmdj delete_model "{\"id\":\"$id\"}")"
      grep -vx "$FILE" "$LEDGER" > "$LEDGER.tmp"; mv "$LEDGER.tmp" "$LEDGER"
    done; exit 0 ;;
  --missing) KEYS="$(python3 -I - "$(cmdj ctx_models '{}')" <<'PY'
import json,sys
models={m["file"]:m for m in json.loads(sys.argv[1])["models"]}
print(" ".join((e["model"]+"-"+e["quant"]).lower() for e in json.load(open("Volocal/Resources/model-catalog.json"))["entries"] if not models.get(e["hfFilename"],{}).get("installed")))
PY
)" ;;
  *) KEYS="$*" ;;
esac
status
# smallest first
ORDER="$(python3 -I - $KEYS <<'PY'
import json,sys
cat={ (e["model"]+"-"+e["quant"]).lower(): e for e in json.load(open("Volocal/Resources/model-catalog.json"))["entries"]}
print(" ".join(sorted(sys.argv[1:], key=lambda k: cat[k]["sizeBytes"])))
PY
)"
for k in $ORDER; do
  read -r FILE _ < <(python3 -I scripts/c01-model.py "$k") || exit 2
  have="$(cmdj ctx_models '{}' | python3 -I -c "import json,sys;print([m['installed'] for m in json.load(sys.stdin)['models'] if m['file']=='$FILE'][0])")"
  [ "$have" = True ] && { echo "$k: already on the phone"; continue; }
  id="$(python3 -I -c "import json;e=[e for e in json.load(open('Volocal/Resources/model-catalog.json'))['entries'] if e['hfFilename']=='$FILE'][0];print(e['hfRepo']+'/'+e['hfFilename'])")"
  echo "== $k: download through the app ($id)"
  out="$(cmdj download_model "{\"id\":\"$id\"}")"; echo "$out" | cut -c1-300
  state="$(cmdj wait_download "{\"id\":\"$id\",\"timeout\":1500}" 1600)"
  echo "$state" | python3 -I -c "import json,sys;d=json.load(sys.stdin);print('  state',d.get('state'),'volumeFreeMB',d.get('volumeFreeMB'))"
  if echo "$state" | python3 -I -c "import json,sys;sys.exit(0 if json.load(sys.stdin).get('state')=='done' else 1)"; then echo "$FILE" >> "$LEDGER"
  else echo "STOP: $k did not download (see state above); nothing after it is attempted"; exit 1; fi
done
status
