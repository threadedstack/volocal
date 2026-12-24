#!/usr/bin/env bash
# S03 on-device validation: the Persona tab of the Settings drawer. Create (sampling override + default model gemma),
# duplicate / select / edit through the real tab controls, selecting applies temperature + model and Default reverts,
# editor save with the mood-instruction preview, the 25% limit blocks an oversized save, reset Default.
# covers: Volocal/Settings Volocal/Persona Volocal/Debug/HarnessCommandsPersona.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/S03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S03"; mkdir -p "$EV"
D=scripts/device.sh
GEMMA="gemma-3-1b-it-Q4_K_M.gguf"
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
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
cleanup() { $D cmd persona_reset '{}' 300 >/dev/null 2>&1; }
trap cleanup EXIT

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
cleanup
if ! $D cmd list_dev_models | grep -q "$GEMMA"; then scripts/fetch-dev-models.sh gemma3-1b > "$EV/fetch-gemma.txt" 2>&1; fi

# Persona tab list, opened inside the Settings drawer.
c 01-open open_settings '{"tab":"persona"}'
st 01-state
ck "$EV/01-state.json" 'r["ui"]["settingsPresented"] and r["ui"]["settingsTab"]=="persona" and r["persona"]["count"]>=1' "Persona tab shows in the drawer"
shot S03-list

# Create with overrides + default model; duplicate and select through the tab's own controls.
c 02-create persona_crud "{\"op\":\"create\",\"name\":\"S03\",\"prompt\":\"You are calm and terse.\",\"samplingOverrides\":{\"temperature\":0.2},\"defaultModelID\":\"$GEMMA\"}"
ID=$(python3 -I -c "import json;print(json.load(open('$EV/02-create.json'))['result']['persona']['id'])")
c 03-dup ui_action "{\"id\":\"persona.duplicate.$ID\"}"; sleep 1
st 03-state
ck "$EV/03-state.json" 'r["persona"]["count"]==3 and "S03 copy" in r["persona"]["names"]' "duplicate via the tab control adds 'S03 copy'"
c 04-select ui_action "{\"id\":\"persona.select.$ID\"}" 240; $D cmd wait_ready '{"timeout":240}' 260 >/dev/null 2>&1
st 04-state
ck "$EV/04-state.json" 'r["persona"]["active"]=="S03" and r["llm"]["sampling"]["temperature"]==0.2 and r["llm"]["loadedModel"]=="'"$GEMMA"'"' "select applies temperature 0.2 and loads gemma"

# Editor: prompt edit + save, mood-instruction preview visible.
c 05-edit ui_action "{\"id\":\"persona.edit.$ID\"}"; sleep 1
c 05-set ui_set_text '{"id":"persona.prompt","text":"You are calm, terse and a little wry."}'
c 05-save ui_action '{"id":"persona.save"}'; sleep 1
st 05-state
ck "$EV/05-state.json" 'r["personaUI"]["editing"]=="'"$ID"'" and r["personaUI"]["lastSaved"]=="S03" and r["personaUI"]["saveError"] is None and any(p["prompt"]=="You are calm, terse and a little wry." for p in r["persona"]["personas"])' "editor save persisted the new prompt"
shot S03-editor

# 25% limit blocks the save; nothing written.
# Over 25% of the loaded n_ctx (automatic per model), so the prompt is sized from it
NCTX=$($D state | python3 -I -c "import json,sys; s=json.load(sys.stdin); s=s.get('result',s); print(s['llm']['context']['nCtx'])")
BIG=$(python3 -I -c "import sys; print('This persona prompt is far too long for the context window. ' * (int(sys.argv[1]) // 16 + 50))" "$NCTX")
c 06-big ui_set_text "{\"id\":\"persona.prompt\",\"text\":\"$BIG\"}"; sleep 1
c 06-save ui_action '{"id":"persona.save"}'; sleep 1
st 06-state
ck "$EV/06-state.json" '"persona.saveBlocked" in (r["personaUI"]["saveError"] or "") and r["persona"]["count"]==3 and all(len(p["prompt"])<200 for p in r["persona"]["personas"] if p["name"]=="S03")' "oversized prompt returns persona.saveBlocked, nothing written"
shot S03-editor-blocked

# Back to the list; Default reverts temperature + model; reset Default.
c 07-back close_settings; c 07-open open_settings '{"tab":"persona"}'
c 08-select-default ui_action '{"id":"persona.select.00000000-0000-0000-0000-00000000D0F1"}' 240; $D cmd wait_ready '{"timeout":240}' 260 >/dev/null 2>&1
st 08-state
ck "$EV/08-state.json" 'r["persona"]["active"]=="Default" and r["llm"]["sampling"]["temperature"]!=0.2 and r["llm"]["loadedModel"]!="'"$GEMMA"'"' "selecting Default reverts temperature and model"
c 09-reset persona_crud '{"op":"reset","target":"Default"}'
ck "$EV/09-reset.json" 'r["persona"]["modified"]==False' "reset Default"
c 10-close close_settings
exit $fail
