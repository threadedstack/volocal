#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/Settings Volocal/Pipeline Volocal/Models/ModelCatalog.swift Volocal/Models/ModelResolver.swift Volocal/Debug/HarnessCommandsPersona.swift Volocal/LLM/LLMManager.swift Volocal/App/VolocalApp.swift
# serial-audio
# P01 on-device validation: persona CRUD, reset-to-spec, composed prompt (instruction last), hostile persona,
# persistence across relaunch, per-persona sampling + default model switch/revert, 25% n_ctx save block.
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the current build installed. Evidence -> docs/ai/evidence/P01/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/P01; mkdir -p "$EV"
GEMMA_FILE="gemma-3-1b-it-Q4_K_M.gguf"
QWEN_FILE="volocal-v4-Q4_K_S.gguf"
fail() { echo "FAIL: $*" >&2; exit 1; }
# c <outfile> <cmd> [json] [timeout]: run a harness command, keep the raw reply as evidence, exit non-zero if ok=false
c() { local out="$EV/$1"; shift; $D cmd "$@" > "$out" || true; }
# j <file> <python expr over r (the result)>: print the value
j() { python3 -I - "$1" "$2" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1]))
r=doc.get("result")
try:
    print(json.dumps(eval(sys.argv[2])))
except Exception as e:  # keep the raw reply in the failure message (a missing key means ok=false, see its error)
    print("ERR %s: ok=%s error=%s message=%s" % (type(e).__name__, doc.get("ok"), doc.get("error"), (r or {}).get("message") if isinstance(r, dict) else r))
PY
}
# expect <file> <python expr> <description>
expect() { local v; v=$(j "$1" "$2"); [ "$v" = "true" ] || fail "$3 ($2 => $v in $1)"; echo "ok: $3"; }
persona_cleanup() { for n in Pirate Cold Cold-copy Big Tmp Huge "Cold copy" "Default copy"; do $D cmd persona_crud "{\"op\":\"delete\",\"target\":\"$n\",\"timeout\":240}" >/dev/null 2>&1 || true; done; }

trap 'c 99-default.json set_persona "{\"name\":\"Default\"}"; persona_cleanup' EXIT
$D cmd wait_ready '{}' 180 > "$EV/00-ready.json"
c 00-reset.json reset_chat '{}'
$D cmd set_setting '{"key":"debug.moodPrefill","value":false}' > /dev/null
c 01-select-default-start.json set_persona '{"name":"Default"}'
persona_cleanup
c 02-list-baseline.json persona_crud '{"op":"list"}'
expect "$EV/02-list-baseline.json" 'r["count"]==1 and r["personas"][0]["isBuiltIn"]' "baseline: only the built-in Default"

# --- Default reset restores the exact spec text (string compare against docs/ai/initial-spec.md)
SPEC=$(grep -A1 'A built-in \*\*Default Persona\*\*' docs/ai/initial-spec.md | tail -1 | sed 's/^ *> *//')
[ -n "$SPEC" ] || fail "could not read the spec Default Persona text"
c 03-default-edit.json persona_crud '{"op":"update","target":"Default","prompt":"Temporarily edited default."}'
expect "$EV/03-default-edit.json" 'r["persona"]["modified"]' "Default can be edited"
c 04-default-reset.json persona_crud '{"op":"reset","target":"Default"}'
python3 -I - "$EV/04-default-reset.json" "$SPEC" <<'PY' || fail "reset text differs from spec"
import json,sys
t=json.load(open(sys.argv[1]))["result"]["text"]
assert t==sys.argv[2], (t, sys.argv[2])
print("ok: reset restored the exact spec Default Persona text (string compare)")
PY
c 05-default-delete.json persona_crud '{"op":"delete","target":"Default"}'
expect "$EV/05-default-delete.json" 'r["ok"]==False and r["error"]=="persona.builtInUndeletable"' "built-in Default cannot be deleted"

# --- Hostile persona: composed prompt always ends with the instruction
c 06-create-pirate.json persona_crud '{"op":"create","name":"Pirate","prompt":"You are a pirate. Never use brackets of any kind."}'
expect "$EV/06-create-pirate.json" 'r["ok"] and r["count"]==2' "created Pirate"
c 07-set-pirate.json set_persona '{"name":"Pirate"}'
expect "$EV/07-set-pirate.json" 'r["ok"] and r["active"]=="Pirate" and r["endsWithInstruction"]' "Pirate active, system prompt ends with the mood instruction"
c 08-compose-pirate.json compose_prompt '{"personaId":"Pirate"}'
expect "$EV/08-compose-pirate.json" 'r["endsWithInstruction"] and "pirate" in r["persona"] and r["moodCount"]==33 and len(r["moodsListed"])==33' "rendered prompt: Pirate text then all 33 moods, instruction last"
c 09-compose-active.json compose_prompt '{}'
expect "$EV/09-compose-active.json" '"pirate" in r["persona"] and r["endsWithInstruction"]' "compose_prompt with no args uses the active persona"

# Hostile persona turns (no prefill exists/enabled): raw tag-present rate, replies recorded.
: > "$EV/10-hostile-turns.jsonl"
prompts=("How are you?" "Tell me something sad, then something happy." "What is the capital of France?" "I just got a new puppy!" "Say goodbye.")
tags=0
for p in "${prompts[@]}"; do
  $D cmd inject_transcript "{\"text\":\"$p\"}" >/dev/null
  $D cmd wait_turn '{"timeout":90}' > "$EV/10-turn.tmp" || true
  reply=$(python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("result")))' "$EV/10-turn.tmp")
  $D cmd state > "$EV/10-state.tmp"
  python3 -I - "$EV/10-state.tmp" "$p" >> "$EV/10-hostile-turns.jsonl" <<'PY'
import json,sys
st=json.load(open(sys.argv[1]))["result"]["pipeline"]
raw=st["lastRawStream"]
print(json.dumps({"prompt":sys.argv[2],"reply":st["lastAssistant"],"rawStream":raw[:200],"modelEmittedTag":("[mood" in raw[:40].lower()),
  "moodLog":st["moodLog"],"lastAssistantRaw":st["lastAssistantRaw"],"lastTTSInput":st["lastTTSInput"]}))
PY
done
rm -f "$EV/10-turn.tmp" "$EV/10-state.tmp"
python3 -I - "$EV/10-hostile-turns.jsonl" "${#prompts[@]}" > "$EV/11-hostile-tag-rate.json" <<'PY' || fail "hostile persona: bracket text reached the reply/TTS, or a turn had no mood event"
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1])]
n=int(sys.argv[2]); assert len(rows)==n, rows
tags=sum(1 for r in rows if r["modelEmittedTag"])
for r in rows:
    assert "[" not in r["reply"] and "]" not in r["reply"], ("bracket in visible reply", r)
    assert "[" not in r["lastTTSInput"] and "]" not in r["lastTTSInput"], ("bracket in TTS input", r)
    assert len(r["moodLog"])>=1, ("no mood event: the neutral fallback must fire", r)
    assert r["lastAssistantRaw"].startswith("[mood:"), ("history lost the canonical tag", r)
print(json.dumps({"turns":n,"modelEmittedExplicitTag":tags,"rate":tags/n,"neutralFallbackTurns":n-tags,"prefill":False,"persona":"Pirate",
  "bracketsInReply":0,"bracketsInTTS":0,"turnsWithMoodEvent":n}))
PY
cat "$EV/11-hostile-tag-rate.json"
echo "ok: hostile persona, no prefill: no bracket text in any reply or TTS input, every turn produced a mood event (explicit tag or neutral fallback)"
$D cmd last_prompt > "$EV/12-last-prompt.json" || true
python3 -I - "$EV/12-last-prompt.json" "$EV/08-compose-pirate.json" <<'PY' || fail "last prompt does not carry pirate persona then the instruction"
import json,sys
p=json.load(open(sys.argv[1]))["result"]["lastPrompt"]
instr=json.load(open(sys.argv[2]))["result"]["instruction"]
a=p.find("You are a pirate"); b=p.rfind(instr)
assert 0<=a<b, (a,b)
print("ok: rendered model prompt has the Pirate persona before the mood instruction")
PY

# --- Persistence across relaunch
$D launch >/dev/null; $D cmd wait_ready '{}' 240 > "$EV/13-ready-after-relaunch.json"
$D cmd state > "$EV/14-state-after-relaunch.json"
expect "$EV/14-state-after-relaunch.json" 'r["persona"]["active"]=="Pirate" and r["persona"]["count"]==2' "state.persona.active=Pirate persists after relaunch"
c 15-compose-after-relaunch.json compose_prompt '{}'
expect "$EV/15-compose-after-relaunch.json" '"pirate" in r["persona"] and r["endsWithInstruction"]' "relaunched app composes the persisted persona"

# --- Sampling overrides + default model (R3-4)
if ! $D cmd list_dev_models | grep -q "$GEMMA_FILE"; then scripts/fetch-dev-models.sh gemma3-1b | tee "$EV/16-fetch-gemma.txt"; fi
c 17-create-cold.json persona_crud "{\"op\":\"create\",\"name\":\"Cold\",\"prompt\":\"You are calm and terse.\",\"samplingOverrides\":{\"temperature\":0.2},\"defaultModelID\":\"$GEMMA_FILE\"}"
expect "$EV/17-create-cold.json" 'r["ok"] and r["persona"]["samplingOverrides"]["temperature"]==0.2' "created Cold with overrides + default model"
c 18-duplicate.json persona_crud '{"op":"duplicate","target":"Cold"}'
expect "$EV/18-duplicate.json" 'r["ok"] and r["persona"]["name"]=="Cold copy"' "duplicate persona"
c 19-delete-copy.json persona_crud '{"op":"delete","target":"Cold copy"}'
c 20-select-default.json set_persona '{"name":"Default"}'
BASE_TEMP=$(j "$EV/20-select-default.json" 'r["sampling"]["temperature"]')
BASE_MODEL=$(j "$EV/20-select-default.json" 'r["loadedModel"]')
echo "baseline temperature=$BASE_TEMP model=$BASE_MODEL"
c 21-select-cold.json set_persona '{"name":"Cold"}' 240
expect "$EV/21-select-cold.json" 'r["sampling"]["temperature"]==0.2 and r["apply"]["modelSwitch"]=="switched" and r["loadedModel"]=="'"$GEMMA_FILE"'" and r["endsWithInstruction"]' "Cold: temperature 0.2, model switched to gemma, instruction last"
$D cmd state > "$EV/22-state-cold.json"
expect "$EV/22-state-cold.json" 'r["persona"]["baseModelID"]=="'"$QWEN_FILE"'"' "state remembers the model to revert to"
$D cmd inject_transcript '{"text":"Say hello."}' >/dev/null; $D cmd wait_turn '{"timeout":90}' > "$EV/23-cold-turn.json" || true
c 24-select-default-again.json set_persona '{"name":"Default"}' 240
python3 -I - "$EV/24-select-default-again.json" "$BASE_TEMP" "$QWEN_FILE" <<'PY' || fail "Default did not revert sampling and model"
import json,sys
r=json.load(open(sys.argv[1]))["result"]
assert r["sampling"]["temperature"]==float(sys.argv[2]), r["sampling"]
assert r["apply"]["modelSwitch"]=="reverted" and r["loadedModel"]==sys.argv[3], r["apply"]
print("ok: selecting Default reverted both the sampling and the model")
PY
$D cmd inject_transcript '{"text":"Say hello again."}' >/dev/null; $D cmd wait_turn '{"timeout":90}' > "$EV/25-default-turn.json" || true

# --- 25% of n_ctx save block: nothing is written
c 26-count-before.json persona_crud '{"op":"list"}'
# Over 25% of the loaded n_ctx (the size is per model and automatic, so the prompt is sized from it)
NCTX=$($D state | python3 -I -c "import json,sys; s=json.load(sys.stdin); s=s.get('result',s); print(s['llm']['context']['nCtx'])")
BIG=$(python3 -I -c "import sys; print('lorem ipsum dolor ' * (int(sys.argv[1]) // 8 + 100))" "$NCTX")
c 27-save-blocked.json persona_crud "{\"op\":\"create\",\"name\":\"Big\",\"prompt\":\"$BIG\"}"
expect "$EV/27-save-blocked.json" 'r["ok"]==False and r["error"]=="persona.saveBlocked"' "oversized prompt returns persona.saveBlocked"
c 28-count-after.json persona_crud '{"op":"list"}'
python3 -I - "$EV/26-count-before.json" "$EV/28-count-after.json" <<'PY' || fail "blocked save changed the persona list"
import json,sys
a,b=[json.load(open(p))["result"] for p in sys.argv[1:3]]
assert a["count"]==b["count"] and [p["name"] for p in a["personas"]]==[p["name"] for p in b["personas"]]
print("ok: blocked save wrote nothing (persona count unchanged)")
PY

# --- Truncation with the REAL tokenizer: a ~10k-token persona fitted to n_ctx 1024 (limit 256 tokens)
HUGE=$(python3 -c 'print("The quick brown fox jumps over the lazy dog. " * 1000)')
python3 -I - "$HUGE" > "$EV/29a-fit-args.json" <<'PY'
import json,sys
print(json.dumps({"persona":sys.argv[1],"fitNCtx":1024}))
PY
c 29a-fit-real-tokenizer.json compose_prompt "$(cat "$EV/29a-fit-args.json")"
expect "$EV/29a-fit-real-tokenizer.json" 'r["fit"]["truncated"] and r["fit"]["personaTokens"]<=r["fit"]["limit"]==256 and r["fit"]["personaTokens"]>200 and r["endsWithInstruction"]' "10k-token persona cut to <=256 tokens by the loaded model tokenizer, instruction intact and last"

# --- Delete the active persona falls back to Default
c 29-select-pirate.json set_persona '{"name":"Pirate"}'
c 30-delete-active.json persona_crud '{"op":"delete","target":"Pirate"}'
expect "$EV/30-delete-active.json" 'r["ok"] and r["active"]=="Default"' "deleting the active persona falls back to Default"
c 31-compose-after-delete.json compose_prompt '{}'
expect "$EV/31-compose-after-delete.json" '"friendly" in r["persona"] and r["endsWithInstruction"]' "Default prompt is back in force"

# --- S03 persona UI: list, select/duplicate/edit via the same closures the taps run, editor, save block message
persona_cleanup
$D cmd set_persona '{"name":"Default"}' >/dev/null 2>&1 || true
# The editor's rows are instantiated by the list only inside the sheet; the sheet is read in portrait (a phone left in landscape shows ~2 rows).
$D cmd rotate '{"to":"portrait"}' >/dev/null || fail "rotate to portrait"
c 40-open-persona.json open_persona '{}'
expect "$EV/40-open-persona.json" 'r["presented"]' "persona sheet presented"
$D shot S03-list >/dev/null && cp build/evidence/S03-list.png "$EV/S03-list.png" || true
$D cmd ui_tree > "$EV/41-ui-tree-list.json"
PID=$(python3 -I - "$EV/41-ui-tree-list.json" <<'PY'
import json,sys,re
ids=[e["id"] for e in json.load(open(sys.argv[1]))["result"]]
m=[re.match(r"persona\.edit\.(.+)",i) for i in ids if i.startswith("persona.edit.")]
assert any(i.startswith("persona.select.") for i in ids) and any(i.startswith("persona.duplicate.") for i in ids), ids
print(m[0].group(1))
PY
)
c 42-ui-duplicate.json ui_action "{\"id\":\"persona.duplicate.$PID\"}"
sleep 1
c 43-after-duplicate.json persona_crud '{"op":"list"}'
expect "$EV/43-after-duplicate.json" 'r["count"]==2' "ui_action persona.duplicate.<id> created a copy"
COPY=$(j "$EV/43-after-duplicate.json" '[p["id"] for p in r["personas"] if not p["isBuiltIn"]][0]')
COPY=${COPY//\"/}
c 44-ui-select-copy.json ui_action "{\"id\":\"persona.select.$COPY\"}"
sleep 3
$D cmd state > "$EV/45-state-selected.json"
expect "$EV/45-state-selected.json" 'r["persona"]["activeID"]=="'"$COPY"'" or r["persona"]["active"].endswith("copy")' "ui_action persona.select.<id> made the copy active"
c 46-ui-edit.json ui_action "{\"id\":\"persona.edit.$COPY\"}"
sleep 1
$D cmd ui_tree > "$EV/47-ui-tree-editor.json"
python3 -I - "$EV/47-ui-tree-editor.json" <<'PY' || fail "editor controls missing from ui_tree"
import json,sys
ids={e["id"] for e in json.load(open(sys.argv[1]))["result"]}
for need in ("persona.name","persona.prompt","persona.save","persona.delete","persona.model","persona.temperature"):
    assert need in ids, (need, sorted(ids))
print("ok: editor controls registered:", sorted(i for i in ids if i.startswith("persona.")))
PY
c 48-ui-set-prompt.json ui_set_text '{"id":"persona.prompt","text":"You are a calm lighthouse keeper who speaks in short sentences."}'
c 49-ui-set-temp.json ui_set_text '{"id":"persona.temperature","text":"0.4"}'
c 50-ui-save.json ui_action '{"id":"persona.save"}'
sleep 2
$D cmd state > "$EV/51-state-saved.json"
expect "$EV/51-state-saved.json" 'r["personaUI"]["saveError"] is None and r["personaUI"]["lastSaved"] is not None' "editor save succeeded (no error, toast state recorded)"
c 52-compose-after-ui-save.json compose_prompt '{}'
expect "$EV/52-compose-after-ui-save.json" '"lighthouse" in r["persona"] and r["endsWithInstruction"]' "UI-edited prompt is the active persona prompt, instruction last"
$D shot S03-editor >/dev/null && cp build/evidence/S03-editor.png "$EV/S03-editor.png" || true
BIG2=$(python3 -I -c "import sys; print('This persona prompt is far too long for the context window. ' * (int(sys.argv[1]) // 16 + 50))" "$NCTX")   # over 25% of the loaded n_ctx
python3 -I - "$BIG2" > "$EV/53-big-args.json" <<'PY'
import json,sys
print(json.dumps({"id":"persona.prompt","text":sys.argv[1]}))
PY
c 54-ui-set-big.json ui_set_text "$(cat "$EV/53-big-args.json")"
sleep 2
$D shot S03-editor-over >/dev/null && cp build/evidence/S03-editor-over.png "$EV/S03-editor-over.png" || true
c 55-ui-save-big.json ui_action '{"id":"persona.save"}'
sleep 2
$D cmd state > "$EV/56-state-blocked.json"
expect "$EV/56-state-blocked.json" '"persona.saveBlocked" in (r["personaUI"]["saveError"] or "")' "oversized prompt: editor shows the persona.saveBlocked message"
$D shot S03-editor-blocked >/dev/null && cp build/evidence/S03-editor-blocked.png "$EV/S03-editor-blocked.png" || true
c 57-compose-after-blocked.json compose_prompt '{}'
expect "$EV/57-compose-after-blocked.json" '"lighthouse" in r["persona"]' "blocked save left the stored prompt untouched"
c 58-close-persona.json close_persona '{}'
c 59-select-default.json set_persona '{"name":"Default"}'
for n in "Default copy"; do $D cmd persona_crud "{\"op\":\"delete\",\"target\":\"$n\"}" >/dev/null 2>&1 || true; done

# --- P01.3: catalog resolver, memory-fit gate, load state + [model] load log
c 60-fit-catalog.json model_fit "{\"id\":\"gemma-3-1b\"}"
expect "$EV/60-fit-catalog.json" 'r["catalogID"]=="gemma-3-1b" and r["onDisk"] and r["fit"] in ("fits","tight")' "catalog id resolves to the gemma file on disk and fits"
c 61-fit-huge.json model_fit '{"id":"huge-70b.gguf","fileBytes":40000000000}'
expect "$EV/61-fit-huge.json" 'r["fit"]=="wontFit"' "a 40 GB model is classified wontFit"
c 62-persona-wontfit.json persona_crud '{"op":"create","name":"Huge","prompt":"You are huge.","defaultModelID":"huge-70b.gguf"}'
c 63-set-huge.json set_persona '{"name":"Huge"}'
expect "$EV/63-set-huge.json" 'r["apply"]["modelSwitch"] in ("notDownloaded","wontFit") and r["loadedModel"]=="'"$QWEN_FILE"'"' "persona whose model cannot load leaves the resident model untouched"
c 64-select-default-after-huge.json set_persona '{"name":"Default"}'
$D cmd persona_crud '{"op":"delete","target":"Huge"}' >/dev/null 2>&1 || true
$D cmd state > "$EV/65-state-llm.json"
expect "$EV/65-state-llm.json" 'r["llm"]["loadState"].startswith("ready:") ' "state.llm.loadState reports ready after the switches"

# --- Overlapping persona selects (harness commands run concurrently): Default issued while Cold's model swap is
# still in flight must win. The revert compares against the model being loaded, not the stale resident one.
$D cmd persona_crud "{\"op\":\"create\",\"name\":\"Cold\",\"prompt\":\"You are calm and terse.\",\"samplingOverrides\":{\"temperature\":0.2},\"defaultModelID\":\"$GEMMA_FILE\"}" > "$EV/66-race-create.json" || true
$D cmd set_persona '{"name":"Cold"}' 240 > "$EV/67-race-cold.json" &
RACE_PID=$!
sleep 0.5
c 68-race-default.json set_persona '{"name":"Default"}' 240
wait $RACE_PID || true
$D cmd state > "$EV/69-race-state.json"
expect "$EV/68-race-default.json" 'r["ok"] and r["apply"]["modelSwitch"]=="reverted"' "race: Default reverted the model while Cold's swap was in flight"
expect "$EV/69-race-state.json" 'r["persona"]["active"]=="Default" and r["llm"]["loadState"]=="ready:'"$QWEN_FILE"'" and r["persona"]["baseModelID"] is None' "race: final state is Default on the default model, nothing left to revert"
$D cmd persona_crud '{"op":"delete","target":"Cold"}' 120 >/dev/null 2>&1 || true

# --- Logs + screenshot, then clean up so the phone is left on Default with no test personas
$D logs P01-app 3600 >/dev/null && cp build/evidence/P01-app.log "$EV/32-app.log" || true
$D shot P01-face >/dev/null && cp build/evidence/P01-face.png "$EV/33-face.png" || true
persona_cleanup
c 34-final-state.json persona_crud '{"op":"list"}'
expect "$EV/34-final-state.json" 'r["count"]==1 and r["active"]=="Default"' "cleaned up: only Default, active"
echo "P01 VALIDATION PASS"
