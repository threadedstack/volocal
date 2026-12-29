#!/usr/bin/env bash
# covers: Volocal/Knowledge/KnowledgePacks.swift Volocal/Settings/KnowledgeSettingsView.swift Volocal/Models/ModelDownloader.swift Volocal/Models/ModelFileStore.swift Volocal/Settings/SettingsTab.swift Volocal/Settings/SettingsRootView.swift Volocal/Models/OnboardingView.swift Volocal/App/SettingsStore.swift
# serial-audio
# K04 on-device validation (iPhone): the Knowledge tab's own controls (`ui_action`, `ui_set_text`) with no Brave key set, so every answer comes from the packs.
# General and Mathematics are downloaded from the real host and installed; `knowledge_run` answers one question from each; typing in the filter narrows the
# list on the screen; Mathematics is removed (its question returns an empty list, General's is still answered); General is removed and the space is returned.
# Evidence -> docs/ai/evidence/K04/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/K04"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/k04-*.json
D=scripts/device.sh
fail=0
c() { local n="k04-$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# ck <file> <python expression over r> <what>
ck() { python3 -I - "$EV/k04-$1.json" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
# until <name> <command> <args> <python expression> <seconds>: runs the command again until the expression holds.
until_ok() {
  local n="$1" cmdname="$2" args="$3" expr="$4" secs="$5" t0=$SECONDS
  while :; do
    c "$n" "$cmdname" "$args"
    python3 -I - "$EV/k04-$n.json" "$expr" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
    [ $((SECONDS - t0)) -ge "$secs" ] && return 1
  done
}
realkey() { python3 -I - <<'PY'
import glob, json, os, re
for f in sorted(glob.glob(os.path.expanduser("~/.config/tdsk/*.yaml"))):
    m = re.search(r"^\s*(BRAVE[A-Z_]*)\s*:\s*['\"]?([^'\"\s#]+)", open(f).read(), re.M)
    if m: print(json.dumps({"key": m.group(2)})); break
PY
}
KEY0=""
# The phone is put back as it was: the Brave key, the tab closed, and no pack installed (the check ends with none).
restore() {
  c 99-open open_settings '{"tab":"knowledge"}'
  c 99-filter ui_set_text '{"id":"knowledge.filter","text":""}'
  # Anything still downloading, checking or installing is stopped (a pack that finishes downloading starts its install, so the cancel is sent again), and
  # both packs are removed, until the screen shows no busy row and the store holds no pack.
  local t0=$SECONDS ids tree_bad
  while :; do
    c 99-tree ui_tree '{}'
    tree_bad=0
    ids=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); assert isinstance(r,list); print(" ".join(e["id"] for e in r if e["id"].startswith("knowledge.pack.cancel.")))' "$EV/k04-99-tree.json" 2>/dev/null) || tree_bad=1
    for id in $ids; do c 99-cancel ui_action "{\"id\":\"$id\"}"; done
    c 99-rm-a knowledge_remove '{"id":"general"}'; c 99-rm-b knowledge_remove '{"id":"mathematics"}'
    c 99-packs knowledge_packs '{}'
    [ "$tree_bad" = 0 ] && [ -z "$ids" ] && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); r=d.get("result",d); sys.exit(0 if r["packs"]==[] and r["passages"]==0 else 1)' "$EV/k04-99-packs.json" && break
    [ $((SECONDS - t0)) -ge 60 ] && { echo "FAIL the phone still has a pack installed or busy at exit"; fail=1; break; }
  done
  c 99-close close_settings '{}'
  if [ -z "$KEY0" ]; then :
  elif [ "$KEY0" = "True" ]; then
    K=$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]) if sys.argv[1] else {}; print(json.dumps({"key":d.get("key","")}))' "$(realkey)")
    c 99-key knowledge_run "$K"
  else c 99-key knowledge_run '{"key":""}'; fi
  rm -f "$ROOT"/build/harness-tmp/*.json
}
trap restore EXIT

$D deploy > "$EV/k04-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-key0 knowledge_run '{}'
KEY0=$(python3 -I -c 'import json; d=json.load(open("'"$EV"'/k04-00-key0.json")); print(d.get("result",d)["keySet"])')
c 00-nokey knowledge_run '{"key":""}'
c 00-clean-a knowledge_remove '{"id":"general"}'; c 00-clean-b knowledge_remove '{"id":"mathematics"}'
c 00-packs knowledge_packs '{}'
ck 00-packs "r['packs']==[]" "no pack is installed at the start"
FILE0=$(python3 -I -c 'import json; d=json.load(open("'"$EV"'/k04-00-packs.json")); print(d.get("result",d)["fileBytes"])')

# 1. The Knowledge tab reads the catalog from the real host and offers Download for the packs.
c 01-open open_settings '{"tab":"knowledge"}'
ck 01-open "r['tab']=='knowledge'" "the Knowledge tab is open"
until_ok 01-tree ui_tree '{}' "any(e['id']=='knowledge.pack.download.general' for e in r)" 90 || fail=1
ck 01-tree "any(e['id']=='knowledge.pack.download.general' for e in r) and any(e['id']=='knowledge.brave.key' for e in r) and any(e['id']=='knowledge.filter' for e in r)" "the catalog came from the real host: General has Download; the key field and the filter are on the screen"

# 2. Typing in the filter narrows the list on the screen; clearing it shows the packs again.
c 02-filter ui_set_text '{"id":"knowledge.filter","text":"math"}'
until_ok 02-tree ui_tree '{}' "sorted(e['id'] for e in r if e['id'].startswith('knowledge.pack.'))==['knowledge.pack.download.mathematics']" 20 || fail=1
ck 02-tree "sorted(e['id'] for e in r if e['id'].startswith('knowledge.pack.'))==['knowledge.pack.download.mathematics']" "the filter 'math' leaves only Mathematics on the screen"
c 02-none ui_set_text '{"id":"knowledge.filter","text":"zzzz"}'
until_ok 02-none-tree ui_tree '{}' "[e['id'] for e in r if e['id'].startswith('knowledge.pack.')]==[]" 20 || fail=1
ck 02-none-tree "[e['id'] for e in r if e['id'].startswith('knowledge.pack.')]==[]" "a filter that matches nothing leaves no pack on the screen"

# 3. Download and install Mathematics (with the filter on it), then General, by the screen's own controls.
c 03-filter ui_set_text '{"id":"knowledge.filter","text":"math"}'
until_ok 03-tree-filter ui_tree '{}' "any(e['id']=='knowledge.pack.download.mathematics' for e in r)" 20 || fail=1
c 03-download-math ui_action '{"id":"knowledge.pack.download.mathematics"}'
c 03-clear ui_set_text '{"id":"knowledge.filter","text":""}'
until_ok 03-tree-clear ui_tree '{}' "any(e['id']=='knowledge.pack.download.general' for e in r)" 20 || fail=1
c 03-download-general ui_action '{"id":"knowledge.pack.download.general"}'
until_ok 03-packs knowledge_packs '{}' "sorted(p['id'] for p in r['packs'] if p['state']=='ready')==['general','mathematics']" 420 || fail=1
ck 03-packs "sorted(p['id'] for p in r['packs'] if p['state']=='ready')==['general','mathematics']" "General and Mathematics are downloaded, checked and installed (ready)"
until_ok 03-tree-ready ui_tree '{}' "any(e['id']=='knowledge.pack.remove.general' for e in r)" 20 || fail=1
FILE1=$(python3 -I -c 'import json; d=json.load(open("'"$EV"'/k04-03-packs.json")); print(d.get("result",d)["fileBytes"])')

# 4. One question from each pack is answered from it.
ask() {
  c "04-$1" knowledge_run "{\"query\":\"$2\"}" 60
  if [ -n "$3" ]; then ck "04-$1" "r['kind']=='ok' and '\"source\": \"offline\"' in r['text'] and '$3' in r['text']" "$2 -> a result holds '$3'"
  else ck "04-$1" "r['text']=='{\"source\": \"offline\", \"results\": []}'" "$2 -> empty list"; fi
}
ask general "When did the Industrial Revolution begin?" "1760"
ask math "Where do Fibonacci numbers appear in biology?" "pineapple"

# 5. Remove Mathematics: its question returns an empty list, General's is still answered.
c 05-filter ui_set_text '{"id":"knowledge.filter","text":"math"}'
until_ok 05-tree ui_tree '{}' "any(e['id']=='knowledge.pack.remove.mathematics' for e in r)" 20 || fail=1
c 05-remove ui_action '{"id":"knowledge.pack.remove.mathematics"}'
until_ok 05-packs knowledge_packs '{}' "[p['id'] for p in r['packs']]==['general']" 120 || fail=1
ck 05-packs "[p['id'] for p in r['packs']]==['general']" "Mathematics is removed; General stays"
ask math-gone "Where do Fibonacci numbers appear in biology?" ""
ask general-after "When did the Industrial Revolution begin?" "1760"

# 6. Remove General: no pack, no row left, and the space is returned.
c 06-clear ui_set_text '{"id":"knowledge.filter","text":""}'
until_ok 06-tree ui_tree '{}' "any(e['id']=='knowledge.pack.remove.general' for e in r)" 20 || fail=1
c 06-remove ui_action '{"id":"knowledge.pack.remove.general"}'
until_ok 06-packs knowledge_packs '{}' "r['packs']==[]" 180 || fail=1
ck 06-packs "r['packs']==[] and r['passages']==0 and r['vectors']==0 and r['articles']==0 and r['freeBytes']==0" "nothing is left after both are removed"
FILE2=$(python3 -I -c 'import json; d=json.load(open("'"$EV"'/k04-06-packs.json")); print(d.get("result",d)["fileBytes"])')
python3 -I - "$FILE0" "$FILE1" "$FILE2" <<'PY' && echo "PASS the file grew with the packs ($FILE1 bytes) and went back to $FILE2 bytes" || { echo "FAIL the space was not returned: $FILE0 -> $FILE1 -> $FILE2"; fail=1; }
import sys
a,b,c=map(int,sys.argv[1:4])
sys.exit(0 if b>a+100_000_000 and c<=a+1_000_000 else 1)
PY

restore; trap - EXIT
[ "$fail" = 0 ] && echo "K04 PASS" || { echo "K04 FAIL"; exit 1; }
