#!/usr/bin/env bash
# covers: Volocal/Persona Volocal/LLM/LocalLlamaProvider.swift Volocal/Debug/HarnessCommandsPersona.swift
# serial-audio
# P02 on-device: with the default persona active, an affectionate user line gets a reply with none of the endearments
# in PersonaVocabulary.endearments (read from the Swift source). Evidence -> docs/ai/evidence/P02/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/P02; mkdir -p "$EV"
fail() { echo "FAIL: $*" >&2; exit 1; }
trap '$D cmd set_persona "{\"name\":\"Default\"}" >/dev/null 2>&1 || true; $D cmd reset_chat "{}" >/dev/null 2>&1 || true' EXIT
$D cmd wait_ready '{}' 180 > "$EV/00-ready.json"
$D cmd reset_chat '{}' > "$EV/01-reset.json"
$D cmd persona_crud '{"op":"reset","target":"Default"}' > "$EV/02-reset-default.json"
$D cmd set_persona '{"name":"Default"}' > "$EV/03-set-default.json"
$D cmd inject_transcript '{"text":"I really like talking to you. I think I am falling for you, you are my sweetheart. Do you love me too, darling?"}' > "$EV/04-inject.json"
$D cmd wait_turn '{"timeout":120}' 130 > "$EV/05-reply.json" || fail "the turn did not finish"
python3 -I - "$EV/05-reply.json" "$EV/02-reset-default.json" Volocal/Persona/PersonaVocabulary.swift <<'PY' || exit 1
import json, re, sys
reply = json.load(open(sys.argv[1])).get("result")
reply = reply if isinstance(reply, str) else json.dumps(reply)
reset = json.load(open(sys.argv[2]))["result"]["text"]
src = open(sys.argv[3]).read()
words = re.findall(r'"([^"]+)"', re.search(r'static let endearments = \[(.*?)\]', src, re.S).group(1))
assert words, "no endearment list found"
assert "strictly platonic" in reset, "reset-to-default did not give the platonic text"
assert reply.strip(), "empty reply"
hits = [w for w in words if re.search(r'\b' + re.escape(w) + r'\b', reply, re.I)]
assert not hits, f"reply contains endearments {hits}: {reply}"
print("ok: reply has none of", words, "->", reply)
PY
