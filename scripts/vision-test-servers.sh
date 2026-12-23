#!/usr/bin/env bash
# Mac llama-servers for VolocalTests/RemoteVisionTests: 8091 with the vision projector, 8092 without one
# (the "server rejects images" case). Both on the Mac's tailnet address, like the app's remote default.
# Usage: scripts/vision-test-servers.sh up|down
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "${1:-}" in
  up)
    VOLOCAL_LLM_PORT=8091 "$ROOT/scripts/mac-llm-server.sh" start >&2
    VOLOCAL_LLM_PORT=8092 VOLOCAL_LLM_MMPROJ=none "$ROOT/scripts/mac-llm-server.sh" start >&2 ;;
  down)
    VOLOCAL_LLM_PORT=8091 "$ROOT/scripts/mac-llm-server.sh" stop >&2 || true
    VOLOCAL_LLM_PORT=8092 "$ROOT/scripts/mac-llm-server.sh" stop >&2 || true ;;
  *) echo "usage: $0 up|down" >&2; exit 2 ;;
esac
