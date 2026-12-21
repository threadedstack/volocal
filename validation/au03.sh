#!/usr/bin/env bash
# AU03 on-device validation: a long spoken reply plays without stutter (the player never runs dry inside a sentence).
# covers: Volocal/Audio/SharedAudioEngine.swift Volocal/TTS/TTSManager.swift vendor/FluidAudio/Sources/FluidAudio/TTS/PocketTTS/Pipeline/PocketTtsModelStore.swift
# serial-audio
# real-thermal: measures real synthesis speed, so it runs under the phone's own thermal state (a throttled phone is not pinned to normal)
# Needs: the app installed (scripts/device.sh deploy) and the device lock held (VOLOCAL_LOCK_OWNER).
# One long LLM reply (synthesis competes with decode) and one short one, on the running app.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
OUT="${AU03_EVIDENCE_DIR:-$ROOT/docs/ai/evidence/AU03}"; mkdir -p "$OUT"
$D cmd wait_ready '{"timeout":180}' 200 >/dev/null || { echo "FAIL: app not ready"; exit 1; }
run() {   # tag prompt
  $D cmd reset_chat >/dev/null 2>&1
  $D cmd tts_capture "{\"llm\":\"$2\"}" 150 > "$OUT/$1.json" || { echo "FAIL: tts_capture $1"; cat "$OUT/$1.json"; exit 1; }
}
run long 'Tell me a long, detailed story about a friendly dragon who learns to bake bread in a mountain village. Make it at least fifteen sentences.'
run short 'Say hello in one short sentence.'
python3 - "$OUT" <<'PY'
import json, sys
out = sys.argv[1]; ok = True
def load(tag):
    d = json.load(open(f"{out}/{tag}.json")); return d.get("result", d)
def gate(name, cond, detail):
    global ok; ok &= bool(cond); print(("PASS" if cond else "FAIL"), name, detail)
l, s = load("long"), load("short")
gate("long reply spoken", l["audioS"] >= 20, f'audioS={l["audioS"]:.1f}')
gate("no stutter inside a sentence (long)", l["starvations"] == 0, f'starvations={l["starvations"]}')
gate("pauses between sentences stay short (long)", l["worstPauseMs"] <= 1500, f'worstPauseMs={l["worstPauseMs"]:.0f} pauses={l["sentencePauses"]}')
gate("no clipping", l["clipped"] == 0 and s["clipped"] == 0, f'clipped={l["clipped"]},{s["clipped"]}')
gate("no stutter (short)", s["starvations"] == 0, f'starvations={s["starvations"]}')
gate("short reply starts promptly", s["firstAudioMs"] <= 4000, f'firstAudioMs={s["firstAudioMs"]:.0f}')
print("AU03", "PASS" if ok else "FAIL"); sys.exit(0 if ok else 1)
PY
