#!/usr/bin/env bash
# covers: Volocal/Tools/CalculateTool.swift Volocal/Tools/Calculator Volocal/Tools/NativeToolCalling.swift Volocal/Tools/ToolLoop.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsTools.swift validation/calc-lib.sh VolocalTests/Resources/calculate-call-calibration.json
# serial-audio
# `calculate` on the phone (task part 2, step 6), the model on the phone: "What's seven times eight?", "What's 15 percent of 80?" and "How long is it from
# 9:15 AM to 4:40 PM?" each make one `calculate` call and are answered with 56, 12 and 7 hours 25 minutes; the same three with the network cut
# (airplane mode); "What is the capital of Canada?" still calls `knowledge_search`; a sum the calculator answers with an error gets no made-up number
# in the reply; the known miss ("A film starts at 7 and runs two hours. When does it end?") is recorded, not asserted.
# Evidence -> docs/ai/evidence/CALC/local/ (each turn: the user's message, the call and its expression, the result line, the reply, the position).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
WHERE=local
EV="$ROOT/docs/ai/evidence/CALC/$WHERE"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
source validation/calc-lib.sh
run_all
