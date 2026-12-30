#!/usr/bin/env bash
# VS01 on-device validation: the companion voice (docs/ai/companion-voice-plan.md section 3, step 3).
# covers: validation/vs01-fx.swift validation/vs01-analysis.py Volocal/Audio Volocal/Settings Volocal/TTS Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsVoice.swift Volocal/Debug/HarnessCommands.swift Volocal/Debug/HarnessCommandsCore.swift
# serial-audio
# Needs: the app installed (scripts/device.sh deploy) and the device lock held (VOLOCAL_LOCK_OWNER).
# Speed 1.0, default voice, the 12 s test line spoken through the real reply path while the local model decodes, three runs:
# effect on + breathing on, effect on + breathing off, effect off. Each run captures the PCM handed to the player (pre-effect)
# the effect chain's output at unity level (chain) and the main mixer's output (post-chain); validation/vs01-analysis.py applies the plan's thresholds
# (level, peak and loudness stage on post; the effect and its match with the offline prototype render on chain).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
D=scripts/device.sh
OUT="${VS01_EVIDENCE_DIR:-$ROOT/docs/ai/evidence/VS01}"; mkdir -p "$OUT"
LINE="Good morning. You slept about seven hours, which is better than last week. I saved the grocery list you mentioned, and I can read it back whenever you want. Oh, and your sister texted about Saturday. Want me to help you plan the day?"
$D cmd wait_ready '{"timeout":180}' 200 >/dev/null || { echo "FAIL: app not ready"; exit 1; }
$D cmd reset_chat >/dev/null 2>&1
$D cmd set_voice '{"voice":"alba","speed":1.0}' >/dev/null || { echo "FAIL: set_voice"; exit 1; }
run() {   # tag effect breathing
  $D cmd set_voice "{\"companionEffect\":$2,\"breathing\":$3}" >/dev/null || { echo "FAIL: set_voice $1"; exit 1; }
  $D state > "$OUT/state-$1.json" 2>/dev/null
  $D cmd tts_capture "{\"text\":\"$LINE\",\"llm\":true}" 150 > "$OUT/capture-$1.json" || { echo "FAIL: tts_capture $1"; cat "$OUT/capture-$1.json"; exit 1; }
  $D pull "Documents/harness/outbox/tts_capture.wav" "$OUT/pre-$1.wav" >/dev/null || { echo "FAIL: pull pre-$1"; exit 1; }
  $D pull "Documents/harness/outbox/tts_capture_post.wav" "$OUT/post-$1.wav" >/dev/null || { echo "FAIL: pull post-$1"; exit 1; }
  $D pull "Documents/harness/outbox/tts_capture_chain.wav" "$OUT/chain-$1.wav" >/dev/null || { echo "FAIL: pull chain-$1"; exit 1; }
}
# The approved prototype recipes (validation/vs01-fx.swift), rendered offline from each run's dry capture, for the match criterion.
mkdir -p "$ROOT/build" "$OUT/proto"
swiftc -O validation/vs01-fx.swift -o "$ROOT/build/vs01-fx" >"$OUT/proto/build.log" 2>&1 || { echo "FAIL: build the prototype renderer"; tail -5 "$OUT/proto/build.log"; exit 1; }
run on_breathing true true
run on_fixed true false
run off false true
$D cmd set_voice '{"companionEffect":true,"breathing":true}' >/dev/null
build/vs01-fx "$OUT/pre-on_fixed.wav" "$OUT/proto" 20-hybrid-dry >/dev/null || { echo "FAIL: render 20-hybrid-dry"; exit 1; }
build/vs01-fx "$OUT/pre-on_breathing.wav" "$OUT/proto" 33-breathing-deep >/dev/null || { echo "FAIL: render 33-breathing-deep"; exit 1; }
python3 validation/vs01-analysis.py "$OUT" | tee "$OUT/vs01-result.txt"
exit "${PIPESTATUS[0]}"
