#!/usr/bin/env bash
# covers: Volocal/Settings Volocal/LLM/RemoteDiagnostics.swift Volocal/App/SettingsStore.swift Volocal/Debug/HarnessCommandsFace.swift scripts/mac-llm-server.sh
# serial-audio
# S04 on-device validation: Settings > Remote shows the default tailnet URL, Test connection against the running Mac
# server shows success with latency and model count, and after the server is stopped shows the failure message.
# Evidence -> docs/ai/evidence/S04/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S04"; mkdir -p "$EV" "$ROOT/build/evidence"
D=scripts/device.sh
BASE=http://100.119.72.125:8080/v1
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
# waits until the Test button's run finished (state.ui.remote.testing false and a result present)
wait_result() {
  for _ in $(seq 1 40); do st "$1"; python3 -I -c "
import json,sys
r=json.load(open('$EV/$1.json')); r=r.get('result',r)['ui']['remote']
sys.exit(0 if (not r['testing'] and r['ok'] is not None) else 1)" && return 0; sleep 0.5; done; return 1
}
trap 'scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start >/dev/null 2>&1' EXIT

scripts/mac-llm-server.sh status >/dev/null 2>&1 || scripts/mac-llm-server.sh start || { echo "FAIL mac server"; exit 1; }
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# Defaults: URL and model name as the app ships them.
c 01-reset set_remote "{\"baseURL\":\"$BASE\",\"modelName\":\"local\"}"
c 02-open open_settings '{"tab":"remote"}'; sleep 0.8
st 02-state
ck "$EV/02-state.json" "r['ui']['settingsTab']=='remote' and r['settings']['llm']['remote']['baseURL']=='$BASE'" "Remote tab shows the default tailnet URL"
# A lazy list registers the controls of the rows it has built: the top rows are read first, then the list is scrolled to its end, and the two lists are one tree.
c 02-tree-top ui_tree '{}'
c 02-scroll ui_scroll_to '{"id":"remote.test"}'
c 02-tree-bottom ui_tree '{}'
python3 -I - "$EV" <<'PY'
import json,sys
ev=sys.argv[1]
def r(n): d=json.load(open(f"{ev}/{n}.json")); return d.get("result",d)
u={e["id"]:e for e in r("02-tree-top")+r("02-tree-bottom")}
json.dump({"result":sorted(u.values(),key=lambda e:e["id"])},open(f"{ev}/02-tree.json","w"))
PY
ck "$EV/02-tree.json" 'all(any(e["id"]==i for e in r) for i in ["remote.baseURL","remote.modelName","remote.apiKey","remote.fetchModels","remote.timeout.inc","remote.test"])' "ui_tree lists the Remote controls"
shot S04-default

# Editing through the controls persists: timeout stepper and URL field.
c 03-inc ui_action '{"id":"remote.timeout.inc"}'
c 03-url ui_set_text "{\"id\":\"remote.baseURL\",\"text\":\"$BASE\"}"
st 03-state
ck "$EV/03-state.json" "r['settings']['llm']['remote']['timeoutSeconds']==3.0 and r['settings']['llm']['remote']['baseURL']=='$BASE'" "timeout stepper and URL field edit the stored config"
c 03-dec ui_action '{"id":"remote.timeout.dec"}'

# Server up: Test connection succeeds with latency + model count.
c 04-scroll ui_scroll_to '{"id":"remote.test"}'
c 04-test ui_action '{"id":"remote.test"}'
wait_result 04-state || { echo "FAIL test never finished"; fail=1; }
ck "$EV/04-state.json" "r['ui']['remote']['ok'] is True and r['ui']['remote']['modelCount']>=1 and r['ui']['remote']['latencyMs']>0 and r['ui']['remote']['resultLine'].startswith('Connected in')" "Test connection ok with latency and model count"
shot S04-ok
c 04-fetch ui_action '{"id":"remote.fetchModels"}'; sleep 1.5
st 04-fetch-state
ck "$EV/04-fetch-state.json" "len(r['ui']['remote']['models'])>=1 and r['ui']['remote']['fetchError'] is None" "Fetch models fills the picker"
c 04-pick ui_action '{"id":"remote.model.0"}'
st 04-pick-state
ck "$EV/04-pick-state.json" "r['settings']['llm']['remote']['modelName']==r['ui']['remote']['models'][0]" "picking a fetched model sets the model name"
c 04-restore set_remote '{"modelName":"local"}'

# Server down: Test connection fails with a message.
scripts/mac-llm-server.sh stop > "$EV/server-stop.log" 2>&1
c 05-scroll ui_scroll_to '{"id":"remote.test"}'
c 05-test ui_action '{"id":"remote.test"}'
wait_result 05-state || { echo "FAIL fail-test never finished"; fail=1; }
ck "$EV/05-state.json" "r['ui']['remote']['ok'] is False and r['ui']['remote']['error'] and r['ui']['remote']['resultLine'].startswith('Failed after')" "Test connection fails with an error after the server stops"
shot S04-fail
scripts/mac-llm-server.sh start > "$EV/server-start.log" 2>&1
$D logs s04 300 >/dev/null 2>&1 || true
grep -h "\[remote.test\]" build/evidence/s04.log 2>/dev/null | tail -4 | tee "$EV/remote-test.log"
c 06-close close_settings '{}'
exit $fail
