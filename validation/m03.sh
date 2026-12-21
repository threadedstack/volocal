#!/usr/bin/env bash
# covers: Volocal/Pipeline Volocal/TTS Volocal/LLM/LocalLlamaProvider.swift Volocal/Face/Mood.swift Volocal/Persona/PromptComposer.swift Volocal/Debug/HarnessCommandsMood.swift Volocal/Audio/SharedAudioEngine.swift scripts/mood-compliance.sh
# serial-audio
# M03 on-device check (iPhone): mood events timed to speech, stage directions and tags never spoken, the local
# `[mood:` prefill on a real turn, and mood-tag compliance of the default model with and without the prefill.
# Needs the current build installed and the device lock held (the reviewer's run). Evidence -> docs/ai/evidence/M03/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
EV="${M03_EVIDENCE_DIR:-$ROOT/docs/ai/evidence/M03}"
mkdir -p "$EV"; rm -f "$EV"/*.json "$EV"/*.txt "$EV"/*.log
fail() { echo "FAIL: $*" >&2; exit 1; }

$D cmd wait_ready '{}' 180 > "$EV/00-ready.json" || fail "app not ready"
$D cmd set_setting '{"key":"debug.moodPrefill","value":true}' > /dev/null
$D cmd set_persona '{"name":"Default"}' > "$EV/01-persona.json" || fail "set_persona Default"
$D cmd reset_chat '{}' > /dev/null

# ---- 1. Ground truth through the real ThinkFilter -> MoodTagParser -> SentenceBuffer -> TTS -> face path --------
TEXT='<think>hmm</think>[mood:happy:3]Great news, that is wonderful! [mood:sad:2]Oh no, I just remembered something sad. *sighs* <mood:excited:3>But wow, look at that amazing sunrise! [mood:sleepy]'
$D cmd audio_levels '{"sampleMs":24000,"intervalMs":30}' 60 > "$EV/10-levels.json" & rec=$!
sleep 1
RUN_T0=$(date -u +%Y-%m-%dT%H:%M:%S)   # the log window starts here: lines from checks that ran earlier in this launch are not this turn's
python3 -I - "$TEXT" > "$EV/10-inject-args.json" <<'PY'
import json,sys; print(json.dumps({"text":sys.argv[1],"chunking":4,"delayMs":8}))
PY
$D cmd inject_assistant "$(cat "$EV/10-inject-args.json")" > "$EV/11-inject.json" || fail "inject_assistant"
$D cmd wait_turn '{"timeout":60}' 70 > "$EV/12-wait.json" || fail "turn did not finish"
$D state > "$EV/13-state.json"
wait $rec
# The app's log store ignores the requested start position on iOS and returns the whole launch, so the window is cut here by timestamp.
$D logs m03-app > /dev/null; awk -v t0="$RUN_T0" '$1 >= t0' build/evidence/m03-app.log > "$EV/app.log"
grep -E "\[mood\] (event|fire)|\[tts\] (start|skip)|\[tts\.in\]" "$EV/app.log" > "$EV/14-log-excerpt.txt"

python3 -I - "$EV" <<'PY' || exit 1
import json, sys, re, datetime
ev = sys.argv[1]
def load(p):
    d = json.load(open(p)); return d.get("result", d)
fails = []
def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c: fails.append(m)
pl = load(f"{ev}/13-state.json")["pipeline"]
fires, began = pl["moodFires"], {b["seg"]: b["atMs"] for b in pl["segmentsBegan"]}
check([f["mood"] for f in fires] == ["happy:3", "sad:2", "excited:3", "sleepy:2"], f"mood fires in order {[f['mood'] for f in fires]}")
check([f["reason"] for f in fires] == ["playback", "playback", "playback", "silent"], f"every text mood fired at playback start, the trailing mood after the audio {[f['reason'] for f in fires]}")
check(all(f["atMs"] >= began[f["seg"]] for f in fires if f["seg"] in began), "no mood fired before its segment's first buffer was scheduled")
check(all(fires[i + 1]["atMs"] - fires[i]["atMs"] >= 800 for i in range(len(fires) - 1)), "fires are spaced by the speech between them (>= 800 ms): " + str([round(fires[i + 1]["atMs"] - fires[i]["atMs"]) for i in range(len(fires) - 1)]))
check(pl["segmentsBegun"] == 3, f"segmentsBegun == 3 ({pl['segmentsBegun']})")
# The speaker really sounds around each text fire (output tap, 30 Hz): rms > 0.01 within [fire-150, fire+300] ms.
lv = load(f"{ev}/10-levels.json")["samples"]
for f in fires[:3]:
    near = [s["outLevel"] for s in lv if f["atMs"] - 150 <= s["monoMs"] <= f["atMs"] + 300]
    check(bool(near) and max(near) > 0.01, f"speaker sounding at fire seg={f['seg']} (peak {max(near or [0]):.3f} over {len(near)} samples)")
silent = fires[3]
tail = [s["outLevel"] for s in lv if silent["atMs"] + 200 <= s["monoMs"] <= silent["atMs"] + 600]
check(bool(tail) and max(tail) < 0.01, f"trailing mood fired when the audio had ended (level after it {max(tail or [1]):.3f})")
check("[mood" not in pl["lastAssistant"] and "<mood" not in pl["lastAssistant"] and "mood:" not in pl["lastAssistant"], "transcript has no mood tag text")
check(pl["lastAssistantRaw"].startswith("[mood:happy:3]"), "history keeps the canonical raw tag for the prompt")
check(not re.search(r"[\[\]<>*]", pl["lastTTSInput"]), f"last TTS input has no brackets/asterisks: {pl['lastTTSInput']!r}")
log = open(f"{ev}/14-log-excerpt.txt").read().splitlines()
tts_in = [l for l in log if "[tts.in]" in l and "normalized=" in l]
check(len(tts_in) == 3 and not any(re.search(r"normalized=\"[^\"]*[\[\]<>*]", l) for l in tts_in), f"{len(tts_in)} TTS inputs, none with brackets/asterisks")
check(not any("sighs" in l.split("normalized=")[-1] for l in tts_in), "*sighs* never reached TTS")
def ms(pattern):
    for l in log:
        if re.search(pattern, l): return datetime.datetime.strptime(l.split()[0], "%Y-%m-%dT%H:%M:%S.%fZ").timestamp()
check(ms(r"\[mood\] fire seg=1 ") is not None and ms(r"\[tts\] start seg=1 ") is not None and ms(r"\[mood\] fire seg=1 ") >= ms(r"\[tts\] start seg=1 "), "log: [mood] fire seg=1 after [tts] start seg=1")
check(ms(r"\[mood\] event=sad@2 seg=1") is not None, "log: [mood] event=sad@2 seg=1")
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail "ground-truth timing"

# ---- 2. A real LLM turn with the local prefill ---------------------------------------------------------------------
$D cmd reset_chat '{}' > /dev/null
$D cmd inject_transcript '{"text":"Tell me something sad, then something happy, one sentence each."}' > /dev/null
$D cmd wait_turn '{"timeout":120}' 130 > "$EV/20-wait.json" || fail "LLM turn did not finish"
$D state > "$EV/21-state.json"
python3 -I - "$EV" <<'PY' || exit 1
import json, sys
ev = sys.argv[1]
pl = json.load(open(f"{ev}/21-state.json")); pl = pl.get("result", pl)["pipeline"]
fails = []
def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c: fails.append(m)
check(pl["lastRawStream"].startswith("[mood:"), f"prefilled stub leads the raw stream: {pl['lastRawStream'][:40]!r}")
check(pl["moodEvents"] >= 1 and len(pl["moodLog"]) >= 1, f"mood events {pl['moodLog']}")
check("[mood" not in pl["lastAssistant"] and "mood:" not in pl["lastAssistant"], "reply text has no mood tag")
check(pl["lastAssistantRaw"].startswith("[mood:"), "history keeps the canonical tag")
check(len(pl["moodFires"]) >= 1 and all(f["reason"] != "nospeech" for f in pl["moodFires"]), f"moods fired with the speech {[(f['mood'], f['reason']) for f in pl['moodFires']]}")
sys.exit(1 if fails else 0)
PY
[ $? = 0 ] || fail "real LLM turn"

# ---- 3. Mood-tag compliance of the default model: without the prefill (gate) and with it ---------------------------
scripts/mood-compliance.sh "$EV" || fail "compliance gate"
echo "M03 validation PASSED"
