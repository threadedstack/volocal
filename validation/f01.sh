#!/usr/bin/env bash
# covers: Volocal/Face/FaceState.swift Volocal/Face/Blend.swift VolocalTests/BlendTests.swift
# F01 on-device validation: BlendTests on the iPhone (settle-time log line), then deploy and confirm the app boots with the new code.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/F01; mkdir -p "$EV"
scripts/device.sh test -only-testing:VolocalTests/BlendTests > "$EV/F01-test-run.log" 2>&1
grep -E "Test Suite 'BlendTests' passed" build/logs/test.log
grep -E "Executed [0-9]+ tests, with 0 failures" build/logs/test.log | tail -1
grep '^\[blend\] settle' build/logs/test.log | tee "$EV/F01-blend-settle.txt"
grep -c "BlendTests .*passed" build/logs/test.log | tee "$EV/F01-test-count.txt"
grep -E "BlendTests" build/logs/test.log | grep -E "passed|failed" > "$EV/F01-blend-cases.txt"
! grep -q failed "$EV/F01-blend-cases.txt"
scripts/device.sh deploy > "$EV/F01-deploy.log" 2>&1
scripts/device.sh cmd wait_ready '{"timeout":120}' 140 | tee "$EV/F01-wait-ready.json"
scripts/device.sh state > "$EV/F01-state.json"
test -s "$EV/F01-state.json"
