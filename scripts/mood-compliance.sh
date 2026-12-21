#!/usr/bin/env bash
# Mood-tag compliance of the loaded model (plan M03 / R3-2), on whatever device scripts/device.sh targets.
#   scripts/mood-compliance.sh [evidence-dir]
# Runs `mood_compliance` (30 emotion-eliciting prompts, 6 consecutive turns) WITHOUT the local `[mood:` prefill (the
# gate: tag-present >= 95% and >= 15 distinct moods for the default model), and with it (10 prompts, 6 turns, reported).
# Writes <dir>/30..34-*.json and M03-compliance.json; exits non-zero when a gate fails.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
EV="${1:-$ROOT/docs/ai/evidence/M03}"; mkdir -p "$EV"
fail() { echo "FAIL: $*" >&2; exit 1; }
$D cmd set_persona '{"name":"Default"}' > /dev/null
comp() { $D cmd mood_compliance "$2" 600 > "$EV/$1.json" || fail "mood_compliance $1"; }
comp 30-noprefill-30 '{"prefill":false,"maxTokens":48}'
comp 31-noprefill-6turns '{"prefill":false,"consecutive":true,"count":6,"maxTokens":48}'
comp 32-prefill-10 '{"prefill":true,"count":10,"maxTokens":48}'
comp 33-prefill-6turns '{"prefill":true,"consecutive":true,"count":6,"maxTokens":48}'
$D cmd compose_prompt '{}' > "$EV/34-compose.json"
python3 -I - "$EV" <<'PY' || exit 1
import json, sys
ev = sys.argv[1]
def load(n):
    d = json.load(open(f"{ev}/{n}.json")); return d.get("result", d)
runs = {"noPrefill30": load("30-noprefill-30"), "noPrefill6Turns": load("31-noprefill-6turns"), "prefill10": load("32-prefill-10"), "prefill6Turns": load("33-prefill-6turns")}
summary = {"model": runs["noPrefill30"]["model"], "instructionTokens": runs["noPrefill30"]["instructionTokens"]}
for k, r in runs.items():
    summary[k] = {x: r[x] for x in ("turns", "tagPresent", "tagPresentRate", "distinctMoods", "distribution", "malformedSpoken", "midReplyTagRate", "invalidNameRate")}
fails = []
def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c: fails.append(m)
n = runs["noPrefill30"]
check("Qwen_Qwen3.5-2B" in summary["model"], f"default model measured: {summary['model']}")
check(n["tagPresentRate"] >= 0.95, f"no-prefill tag-present {n['tagPresentRate']:.2f} >= 0.95")
check(n["distinctMoods"] >= 15, f"no-prefill distinct moods {n['distinctMoods']} >= 15")
check(runs["noPrefill6Turns"]["tagPresentRate"] >= 0.95, f"6 consecutive turns tag-present {runs['noPrefill6Turns']['tagPresent']}/6")
check(runs["prefill10"]["tagPresentRate"] >= 0.95 and runs["prefill6Turns"]["tagPresentRate"] >= 0.95, "with the prefill every reply starts with a tag")
check(all(r["malformedSpoken"] == 0 for r in runs.values()), "no malformed tag text left in speech")
summary["gate"] = {"tagPresentRate>=0.95": n["tagPresentRate"] >= 0.95, "distinctMoods>=15": n["distinctMoods"] >= 15, "failures": fails}
json.dump(summary, open(f"{ev}/M03-compliance.json", "w"), indent=2, sort_keys=True)
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail "compliance gate"
