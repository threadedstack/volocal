#!/usr/bin/env bash
# covers: Volocal/Knowledge/KnowledgeStore.swift Volocal/Knowledge/KnowledgeSearch.swift Volocal/Memory/TimelineSearch.swift Volocal/Memory/TimelineStore.swift Volocal/Memory/MemoryEmbedder.swift Volocal/Debug/HarnessCommandsKnowledge.swift docs/ai/evidence/K02/calibration.json VolocalTests/Resources/knowledge-fixture.vkp VolocalTests/Resources/knowledge-fixture-b.vkp
# serial-audio
# K02 on-device validation (iPhone): the offline search with the real search model, the fitted cut and the chat model loaded.
# The two fixture packs are copied to the phone and installed by the store's own install. Each fixture question has the passage that holds its answer
# among its results (`knowledge_run`, no key set, so the answer comes from the packs); questions about subjects in no pack return an empty list;
# with one pack removed the other still answers and the first no longer does; the installed rows are all gone after both are removed.
# Evidence -> docs/ai/evidence/K02/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/K02"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/k02-*.json
D=scripts/device.sh
RES="$ROOT/VolocalTests/Resources"
fail=0
c() { local n="k02-$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
# ck <file> <python expression over r> <what>
ck() { python3 -I - "$EV/k02-$1.json" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
restore() { c 99-remove-a knowledge_remove '{"id":"knowledge-fixture"}'; c 99-remove-b knowledge_remove '{"id":"knowledge-fixture-b"}'; }
trap restore EXIT

$D deploy > "$EV/k02-deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-clean knowledge_remove '{"id":"knowledge-fixture"}'; c 00-clean-b knowledge_remove '{"id":"knowledge-fixture-b"}'
c 00-nokey knowledge_run '{"key":""}'

for f in knowledge-fixture knowledge-fixture-b; do
  $D push "$RES/$f.vkp" "Documents/$f.vkp" > /dev/null || { echo "FAIL push $f"; exit 1; }
  c "01-install-$f" knowledge_install "{\"file\":\"$f.vkp\"}" 300
  ck "01-install-$f" "r['pack']['state']=='ready'" "$f installed and ready"
done
c 02-packs knowledge_packs '{}'
ck 02-packs "len(r['packs'])==2 and r['calibrationForThisApp'] and r['cut']>0" "two packs ready; the shipped cut is for this search model and pack format"

# ask <name> <query> <needle>: the offline result holds the passage with <needle>; <needle> empty = an empty list is expected.
ask() {
  c "03-$1" knowledge_run "{\"query\":\"$2\"}" 60
  if [ -n "$3" ]; then ck "03-$1" "r['kind']=='ok' and '\"source\": \"offline\"' in r['text'] and '$3' in r['text']" "$2 -> a result holds '$3'"
  else ck "03-$1" "r['text']=='{\"source\": \"offline\", \"results\": []}'" "$2 -> empty list"; fi
}
ask octopus "How many hearts does an octopus have?" "three hearts"
ask tortoise "How long do tortoises live?" "150 years"
ask panda "What do giant pandas eat?" "25 bamboo species"
ask panama "When was the Panama Canal opened?" "opened the canal in 1914"
ask machu "When was Machu Picchu built?" "15th-century Inca citadel"
ask bread "How do I bake sourdough bread at home?" ""
ask mongolia "What is the capital of Mongolia?" ""
ask transistor "How does a transistor work?" ""

# One pack removed: the other still answers, the removed one no longer does.
c 04-remove-a knowledge_remove '{"id":"knowledge-fixture"}'
ck 04-remove-a "[p['id'] for p in r['packs']]==['knowledge-fixture-b']" "the animals pack is removed"
ask panama-after "When was the Panama Canal opened?" "opened the canal in 1914"
ask octopus-after "How many hearts does an octopus have?" ""
c 05-remove-b knowledge_remove '{"id":"knowledge-fixture-b"}'
c 05-packs knowledge_packs '{}'
ck 05-packs "r['packs']==[] and r['passages']==0 and r['vectors']==0 and r['articles']==0 and r['freeBytes']==0" "nothing is left after both are removed"
c 06-none knowledge_run '{"query":"When was the Panama Canal opened?"}' 60
ck 06-none "r['kind']=='error'" "with no pack installed the answer is the error line"

[ "$fail" = 0 ] && echo "K02 PASS" || { echo "K02 FAIL"; exit 1; }
