#!/usr/bin/env bash
# Downloads the dev GGUFs listed in scripts/dev-models.json ON THE PHONE (harness `fetch_model`),
# then verifies the on-device SHA-256 against (a) the pin in dev-models.json and (b) the live
# Hugging Face tree lfs oid. Usage: scripts/fetch-dev-models.sh [name ...]   (default: all)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JSON="$ROOT/scripts/dev-models.json"
OUT="$ROOT/build/evidence"; mkdir -p "$OUT"
want=("$@")
count=$(plutil -extract models raw -o - "$JSON")
rc=0
for ((i = 0; i < count; i++)); do
  name=$(plutil -extract "models.$i.name" raw -o - "$JSON")
  if [ ${#want[@]} -gt 0 ] && [[ ! " ${want[*]} " =~ " $name " ]]; then continue; fi
  repo=$(plutil -extract "models.$i.repo" raw -o - "$JSON")
  file=$(plutil -extract "models.$i.file" raw -o - "$JSON")
  size=$(plutil -extract "models.$i.size" raw -o - "$JSON")
  pin=$(plutil -extract "models.$i.sha256" raw -o - "$JSON")
  hf=$(curl -sf "https://huggingface.co/api/models/$repo/tree/main" | python3 -I -c "
import json,sys
for f in json.load(sys.stdin):
    if f['path']=='$file': print(f['lfs']['oid'], f['size'])")
  hf_sha=${hf%% *}; hf_size=${hf##* }
  [ "$hf_sha" = "$pin" ] && [ "$hf_size" = "$size" ] || { echo "$name: HF tree ($hf) differs from pin ($pin $size)"; rc=1; continue; }
  echo "== $name: fetching $file ($size bytes) on device"
  res="$OUT/H01-fetch-$name.json"
  timeout=$(( size / 1000000 + 120 ))   # allow ~1 MB/s worst case
  "$ROOT/scripts/device.sh" cmd fetch_model "{\"url\":\"https://huggingface.co/$repo/resolve/main/$file\",\"dest\":\"$file\",\"expectedSize\":$size,\"timeout\":$timeout}" > "$res" || { cat "$res"; rc=1; continue; }
  got=$(grep -oE '"sha256" : "[0-9a-f]+"' "$res" | grep -oE '[0-9a-f]{64}')
  if [ "$got" = "$pin" ]; then echo "$name: sha256 OK ($got)"; else echo "$name: SHA MISMATCH got=$got want=$pin"; rc=1; fi
done
exit $rc
