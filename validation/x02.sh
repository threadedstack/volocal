#!/usr/bin/env bash
# X02 on-device validation: sustained FPS/memory under load (perf-run.sh, Perf build): renderHz >= 55, p95 <= 20 ms,
# allocs/frame within budget, footprint plateau, thermal not critical, no memory warnings; with the governor on the face
# holds the reduced rate; xctrace Allocations trace saved.
# covers: scripts/perf-run.sh Volocal/Debug/HarnessCommandsPerf.swift Volocal/Face Volocal/App/FaceHomeView.swift
# covers: Volocal/App/ThermalGovernor.swift Volocal/Debug/MetricsOverlay.swift
# serial-audio
# real-thermal
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
SECONDS_RUN="${SECONDS_RUN:-120}" GOV_SECONDS=30 TRACE_S=30 exec scripts/perf-run.sh
