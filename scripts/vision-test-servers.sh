#!/usr/bin/env bash
# Mac llama-servers for VolocalTests/RemoteVisionTests: 8091 with the vision projector, 8092 without one
# (the "server rejects images" case). One pair serves every lane and worktree: each user registers as a holder
# (a file named by its pid under the main repo's build/vision-servers/); `up` starts the pair when it is not
# running, `down` removes the holder and stops the pair only when no live holder is left. Holders whose process
# died (budget abort, Ctrl-C, kill -9) are pruned, so nothing is orphaned and one lane's `down` never stops
# servers another lane still uses.
# Usage: scripts/vision-test-servers.sh up|down [holder-pid]   (holder defaults to the caller's pid)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="$(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
DIR="$MAIN/build/vision-servers"; LOCK="$DIR/lock.d"
mkdir -p "$DIR"
holder="${2:-$PPID}"

lock() {
  local n=0
  until mkdir "$LOCK" 2>/dev/null; do
    # a lock older than 10 minutes belongs to a dead script
    if [ -d "$LOCK" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]; then rmdir "$LOCK" 2>/dev/null || true; fi
    n=$((n + 1)); [ $n -gt 3000 ] && { echo "vision-test-servers: lock timeout" >&2; exit 1; }
    sleep 0.2
  done
}
unlock() { rmdir "$LOCK" 2>/dev/null || true; }
live_holders() {
  local f n=0
  for f in "$DIR"/holder-*; do
    [ -e "$f" ] || continue
    if kill -0 "${f##*holder-}" 2>/dev/null; then n=$((n + 1)); else rm -f "$f"; fi
  done
  echo $n
}
start_pair() {
  VOLOCAL_LLM_PORT=8091 "$ROOT/scripts/mac-llm-server.sh" start >&2
  VOLOCAL_LLM_PORT=8092 VOLOCAL_LLM_MMPROJ=none "$ROOT/scripts/mac-llm-server.sh" start >&2
}
stop_pair() {
  VOLOCAL_LLM_PORT=8091 "$ROOT/scripts/mac-llm-server.sh" stop >&2 || true
  VOLOCAL_LLM_PORT=8092 "$ROOT/scripts/mac-llm-server.sh" stop >&2 || true
}

case "${1:-}" in
  up)
    lock; trap unlock EXIT
    live_holders >/dev/null
    : > "$DIR/holder-$holder"
    start_pair ;;
  down)
    lock; trap unlock EXIT
    rm -f "$DIR/holder-$holder"
    [ "$(live_holders)" = 0 ] && stop_pair || echo "vision servers still in use by another run" >&2 ;;
  *) echo "usage: $0 up|down [holder-pid]" >&2; exit 2 ;;
esac
