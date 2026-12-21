#!/usr/bin/env bash
# S01 on-device validation: the drawer's Settings button opens the settings shell; open_settings{tab} shows each of
# Brain/Persona/Remote/Voice/Face (state.ui.settingsTab, screenshot per tab); a tab control switches tabs; Done and
# close_settings dismiss it back to the face.
# covers: Volocal/Settings Volocal/App Volocal/Debug/HarnessCommandsFace.swift
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/S01/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S01"; mkdir -p "$EV"
D=scripts/device.sh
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

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260

# The drawer's Settings button opens the shell (F06.2).
c 01-open-drawer ui_action '{"id":"face.toggleDrawer"}'; sleep 0.6
c 01-open-settings ui_action '{"id":"drawer.settings"}'; sleep 1
st 01-state
ck "$EV/01-state.json" 'r["ui"]["settingsPresented"]==True and r["ui"]["settingsTab"]=="brain"' "drawer Settings opens the shell on Brain"

# Each tab via the harness, state + screenshot.
for t in brain persona remote voice face; do
  c "02-open-$t" open_settings "{\"tab\":\"$t\"}"
  st "02-state-$t"
  ck "$EV/02-state-$t.json" "r['ui']['settingsPresented']==True and r['ui']['settingsTab']=='$t'" "open_settings $t -> state.ui.settingsTab=$t"
  shot "S01-$t"
done
c 02-ui-tree ui_tree '{}'; cp "$EV/02-ui-tree.json" "$EV/S01-ui_tree.json"
ck "$EV/02-ui-tree.json" 'all(any(e["id"]==i for e in r) for i in ["settings.done"]+["settings.tab."+t for t in ["brain","persona","remote","voice","face"]])' "ui_tree lists Done and all five tab controls"

# A tab control switches tabs (same closure the tap runs); Done dismisses.
c 03-tab ui_action '{"id":"settings.tab.remote"}'; sleep 0.5
st 03-state
ck "$EV/03-state.json" 'r["ui"]["settingsTab"]=="remote"' "settings.tab.remote switches to Remote"
c 04-done ui_action '{"id":"settings.done"}'; sleep 1
st 04-state
ck "$EV/04-state.json" 'r["ui"]["settingsPresented"]==False and r["ui"]["settingsTab"] is None' "Done dismisses the shell"
c 05-reopen open_settings '{"tab":"voice"}'
c 05-close close_settings '{}'
st 05-state-closed
ck "$EV/05-state-closed.json" 'r["ui"]["settingsPresented"]==False and r["ui"]["screen"]=="face"' "close_settings returns to the face"
shot S01-closed
exit $fail
