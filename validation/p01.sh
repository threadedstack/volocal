#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/Debug/HarnessCommandsPersona.swift Volocal/LLM/LLMManager.swift Volocal/App/VolocalApp.swift
# serial-audio
# P01 on-device validation: persona CRUD, reset-to-spec, composed prompt (instruction last), hostile persona,
# persistence across relaunch, per-persona sampling + default model switch/revert, 25% n_ctx save block.
# Needs the device lock (VOLOCAL_LOCK_OWNER) and the current build installed. Evidence -> docs/ai/evidence/P01/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/P01; mkdir -p "$EV"
GEMMA_FILE="gemma-3-1b-it-Q4_K_M.gguf"
QWEN_FILE="Qwen_Qwen3.5-2B-Q4_K_S.gguf"
fail() { echo "FAIL: $*" >&2; exit 1; }
# c <outfile> <cmd> [json] [timeout]: run a harness command, keep the raw reply as evidence, exit non-zero if ok=false
c() { local out="$EV/$1"; shift; $D cmd "$@" > "$out" || true; }
# j <file> <python expr over r (the result)>: print the value
j() { python3 -I - "$1" "$2" <<'PY'
import json,sys
r=json.load(open(sys.argv[1])).get("result")
print(json.dumps(eval(sys.argv[2])))
PY
}
# expect <file> <python expr> <description>
expect() { local v; v=$(j "$1" "$2"); [ "$v" = "true" ] || fail "$3 ($2 => $v in $1)"; echo "ok: $3"; }
persona_cleanup() { for n in Pirate Cold Cold-copy Big Tmp "Cold copy"; do $D cmd persona_crud "{\"op\":\"delete\",\"target\":\"$n\"}" >/dev/null 2>&1 || true; done; }

$D cmd wait_ready '{}' 180 > "$EV/00-ready.json"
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
  echo "{\"prompt\":\"$p\",\"reply\":$reply}" >> "$EV/10-hostile-turns.jsonl"
  echo "$reply" | grep -q '\[mood:' && tags=$((tags+1))
done
rm -f "$EV/10-turn.tmp"
echo "{\"turns\":${#prompts[@]},\"tagPresent\":$tags,\"rate\":$(python3 -c "print($tags/${#prompts[@]})"),\"prefill\":false,\"persona\":\"Pirate\"}" | tee "$EV/11-hostile-tag-rate.json"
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
BIG=$(python3 -c 'print("lorem ipsum dolor " * 400)')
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

# --- Logs + screenshot, then clean up so the phone is left on Default with no test personas
$D logs P01-app 600 >/dev/null && cp build/evidence/P01-app.log "$EV/32-app.log" || true
$D shot P01-face >/dev/null && cp build/evidence/P01-face.png "$EV/33-face.png" || true
persona_cleanup
c 34-final-state.json persona_crud '{"op":"list"}'
expect "$EV/34-final-state.json" 'r["count"]==1 and r["active"]=="Default"' "cleaned up: only Default, active"
echo "P01 VALIDATION PASS"
