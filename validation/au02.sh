#!/usr/bin/env bash
# AU02 on-device validation: output RMS tap (playback-synchronous), TTS speed (time-pitch), AEC with the mic live.
# covers: Volocal/Audio Volocal/TTS Volocal/Debug/HarnessCommandsCore.swift Volocal/App/SettingsStore.swift
# serial-audio
# Needs: the app installed (scripts/device.sh deploy) and the device lock held (VOLOCAL_LOCK_OWNER).
# One cold launch (no warm-up utterance) with the mic active: speak at 1.0x, then at 1.3x. Gates the output tap, speed,
# AEC level and that the assistant's own voice causes no barge-in, self-interrupt or user turn. Then a Mac `say`
# mic-liveness check. Every run is gated, none repeated or dropped.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
OUT="${AU02_EVIDENCE_DIR:-$ROOT/docs/ai/evidence/AU02}"
mkdir -p "$OUT"; rm -f "$OUT"/*.json "$OUT"/*.csv "$OUT"/*.txt
RUN_START="$(date -u +%Y-%m-%dT%H:%M:%S)"
TEXT="This is a test of the output level meter."

cold_launch() {   # relaunch cold, mic on
  $D terminate >/dev/null 2>&1; $D launch >/dev/null 2>&1
  $D cmd wait_ready '{}' 120 >/dev/null || { echo "FAIL: app not ready"; exit 1; }
  $D cmd toggle_listening '{}' >/dev/null
  for _ in $(seq 1 20); do $D state 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);r=d.get("result",d);sys.exit(0 if (r.get("audio") or {}).get("inputCaptureActive") else 1)' && break; sleep 0.5; done
}
speak() {   # tag speed
  $D cmd set_voice "{\"speed\":$2}" > "$OUT/set-voice-$1.json" || { echo "FAIL: set_voice"; cat "$OUT/set-voice-$1.json"; exit 1; }
  $D cmd audio_levels '{"sampleMs":8000,"intervalMs":50}' 60 > "$OUT/levels-$1.json" & local rec=$!
  sleep 1.5
  $D cmd speak_test "{\"text\":\"$TEXT\"}" 90 > "$OUT/speak-$1.json"
  wait $rec
}
cold_launch
barge() { $D state 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);r=d.get("result",d).get("barge",{});print(json.dumps({k:r.get(k) for k in ("bargeIns","selfInterrupts","echoRejects","gateRejects")}))'; }
barge > "$OUT/barge-before.json"
speak cold1 1.0
cp "$OUT/speak-cold1.json" "$OUT/speak-s100.json"; cp "$OUT/levels-cold1.json" "$OUT/levels-s100.json"
speak s130 1.3
sleep 2; barge > "$OUT/barge-after.json"
$D state 2>/dev/null | python3 -c 'import sys,json;d=json.load(sys.stdin);r=d.get("result",d).get("pipeline",{});print(json.dumps({"currentTranscript":r.get("currentTranscript"),"partialTranscript":r.get("partialTranscript")}))' > "$OUT/state-after.json"
$D cmd set_voice '{"speed":1.0}' >/dev/null
$D logs au02-app >/dev/null; cp build/evidence/au02-app.log "$OUT/app.log" 2>/dev/null
grep -E "\[audio\.out\]|\[tts\] (spoke|done)|AEC primed" "$OUT/app.log" | awk -v s="$RUN_START" '$1 >= s' > "$OUT/log-excerpt.txt"

$D cmd audio_levels '{"sampleMs":4000,"intervalMs":50}' 40 > "$OUT/levels-mic-live.json" & live=$!
sleep 1; scripts/say-to-phone.sh "Testing the microphone input, one two three four five." -v Samantha; wait $live
MACQ=$([ -f "$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')/build/MAC_QUIET" ] && echo 1 || echo 0)
MACQ=$MACQ python3 - "$OUT" <<'PY'
import json, sys, csv, re, os
out = sys.argv[1]
def load(p):
    d = json.load(open(p)); return d.get("result", d)
fails = []
def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c: fails.append(m)
summary = []
for tag in ("cold1", "s130"):
    speed = 1.3 if tag == "s130" else 1.0
    sp, lv = load(f"{out}/speak-{tag}.json"), load(f"{out}/levels-{tag}.json")
    start, done = sp["startedAtMs"], sp["doneAtMs"]
    rows = [(s["monoMs"], s["outLevel"], s["inLevel"]) for s in lv["samples"]]
    with open(f"{out}/levels-{tag}.csv", "w") as f:
        w = csv.writer(f); w.writerow(["t_ms", "out", "in"])
        for t, o, i in rows: w.writerow([round(t - start, 1), round(o, 4), round(i, 4)])
    during = [o for t, o, _ in rows if start <= t <= done]
    before = [o for t, o, _ in rows if t < start]
    after = [o for t, o, _ in rows if t > done + 200]
    exp = sp["sourceAudibleMs"] / speed
    check(sp.get("speed") == speed, f"{tag}: speed applied = {sp.get('speed')}")
    check(lv["speechSamples"] >= 0.5 * exp / 50, f"{tag}: speech observed (speechSamples {lv['speechSamples']})")
    check(before and max(before) == 0, f"{tag}: output level 0 before speech")
    check(during and max(during) > 0.3, f"{tag}: output rises during speech (peak {max(during or [0]):.2f})")
    check(after and max(after) == 0, f"{tag}: output 0 within 200 ms after [tts] done")
    check(abs(sp["spokeMs"] - exp) / exp < 0.15, f"{tag}: spokeMs {sp['spokeMs']:.0f} ~ sourceAudibleMs/speed {exp:.0f}")
    check(20 <= sp["outputHz"] <= 40, f"{tag}: output tap {sp['outputHz']:.1f} Hz ~ 30")
    ids, p95, pk = lv["inputDuringSpeech"], lv["inputDuringSpeechP95"], lv["inputDuringSpeechPeak"]
    check(ids < 0.15 and p95 < 0.15 and pk < 0.15, f"{tag}: AEC inputDuringSpeech mean {ids:.3f} p95 {p95:.3f} peak {pk:.3f}, all < 0.15")
    summary.append(f"{tag}: mean {ids:.3f} p95 {p95:.3f} peak {pk:.3f} speechSamples {lv['speechSamples']}")
open(f"{out}/aec-summary.txt", "w").write("\n".join(summary) + "\n")
a, b = load(f"{out}/speak-s100.json"), load(f"{out}/speak-s130.json")
ra, rb = a["spokeMs"] / a["sourceAudibleMs"], b["spokeMs"] / b["sourceAudibleMs"]
check(1.15 <= ra / rb <= 1.45, f"speedup 1.0x {ra:.3f} vs 1.3x {rb:.3f} = {ra/rb:.2f} ~ 1.3")
b0, b1 = load(f"{out}/barge-before.json"), load(f"{out}/barge-after.json")
check(all(b1[k] == b0[k] for k in b0), f"own voice caused no barge-in / self-interrupt / echo reject / gate reject ({b0} -> {b1})")
st = load(f"{out}/state-after.json")
check(st["currentTranscript"] == "" and st["partialTranscript"] == "", f"no user turn from the assistant's own voice ({st})")
lv = load(f"{out}/levels-mic-live.json")
if os.environ.get("MACQ") == "1": print("SKIP mic live: Mac speaker is quiet by user request")
else: check(lv["inputPeak"] > 10 * max(lv["inputIdle"], 1e-6) and lv["inputPeakLevel"] > 0.05, f"mic live: Mac say registers (peak level {lv['inputPeakLevel']:.2f})")
log = open(f"{out}/log-excerpt.txt").read()
check(re.search(r"\[audio\.out\] rate≈(2[6-9]|3[0-4])Hz", log) is not None, "log has [audio.out] rate≈30Hz")
check("[tts] spoke ms=" in log and "[tts] done" in log, "log has [tts] spoke / done")
check("AEC primed" in log, "log has AEC primed")
sys.exit(1 if fails else 0)
PY
