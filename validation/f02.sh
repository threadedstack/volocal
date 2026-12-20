#!/usr/bin/env bash
# covers: Volocal/Face/MoodExpressions.swift Volocal/Face/Mood.swift VolocalTests/MoodExpressionTests.swift
# F02 on-device validation: MoodExpressionTests on the iPhone (prints min pairwise distance), then deploy and confirm the app boots.
# The `face_state.target` check after `set_mood` needs F03's harness commands (gaps.md row 35, owner F03).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
EV=docs/ai/evidence/F02; mkdir -p "$EV"
scripts/device.sh test -only-testing:VolocalTests/MoodExpressionTests > "$EV/F02-test-run.log" 2>&1
grep -E "Test Suite 'MoodExpressionTests' passed" build/logs/test.log
grep -E "Executed [0-9]+ tests, with 0 failures" build/logs/test.log | tail -1
grep '^\[mood\] min pairwise' build/logs/test.log | tee "$EV/F02-pairwise.txt"
grep -E "MoodExpressionTests" build/logs/test.log | grep -E "passed|failed" | grep Case > "$EV/F02-cases.txt"
! grep -q failed "$EV/F02-cases.txt"
scripts/device.sh deploy > "$EV/F02-deploy.log" 2>&1
scripts/device.sh cmd wait_ready '{"timeout":120}' 140 | tee "$EV/F02-wait-ready.json"
