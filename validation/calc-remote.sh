#!/usr/bin/env bash
# covers: Volocal/Tools/CalculateTool.swift Volocal/Tools/Calculator Volocal/Tools/NativeToolCalling.swift Volocal/Tools/ToolLoop.swift Volocal/Pipeline/VoicePipeline.swift Volocal/Debug/HarnessCommandsTools.swift Volocal/LLM/RemoteOpenAIProvider.swift validation/calc-lib.sh scripts/mac-llm-server.sh
# serial-audio
# `calculate` through the Mac server (task part 2, step 6), the same expectations as validation/calc.sh with the model on the Mac (llama-server, tools
# adapter): the three sums, the capital of Canada through `knowledge_search`, a calculator error with no made-up number, the known miss recorded. The
# airplane-mode run is the phone's alone: the remote model needs the network.
# Evidence -> docs/ai/evidence/CALC/remote/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
WHERE=remote
EV="$ROOT/docs/ai/evidence/CALC/$WHERE"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
source validation/calc-lib.sh
run_all
