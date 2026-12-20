#!/usr/bin/env bash
# Exclusive iPhone lock shared by parallel agents (all worktrees use the main repo's lock dir).
#   scripts/device-lock.sh acquire <owner> [waitSeconds=7200]   # blocks until held
#   scripts/device-lock.sh release <owner>
#   scripts/device-lock.sh status
#   scripts/device-lock.sh check            # exit 1 if held by someone other than $VOLOCAL_LOCK_OWNER
# A lock is stale (auto-broken) after 60 min without a heartbeat; `acquire` by the holder refreshes it.
set -euo pipefail
MAIN="$(git -C "$(dirname "$0")" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
LOCK="$MAIN/build/device.lock"
STALE=3600
mkdir -p "$MAIN/build"

owner_of() { cat "$LOCK/owner" 2>/dev/null || echo ""; }
age() { echo $(( $(date +%s) - $(stat -f %m "$LOCK/owner" 2>/dev/null || date +%s) )); }

case "${1:-}" in
  acquire)
    me="${2:?owner}"; wait="${3:-7200}"; deadline=$((SECONDS + wait))
    while :; do
      if mkdir "$LOCK" 2>/dev/null; then echo "$me" > "$LOCK/owner"; echo "LOCKED by $me"; exit 0; fi
      cur="$(owner_of)"
      if [ "$cur" = "$me" ]; then touch "$LOCK/owner"; echo "LOCKED by $me (refreshed)"; exit 0; fi
      if [ "$(age)" -gt "$STALE" ]; then echo "breaking stale lock held by '$cur'" >&2; rm -rf "$LOCK"; continue; fi
      [ $SECONDS -ge $deadline ] && { echo "TIMEOUT waiting for device lock (held by '$cur')"; exit 1; }
      sleep 10
    done ;;
  release)
    me="${2:?owner}"; [ "$(owner_of)" = "$me" ] && rm -rf "$LOCK" && echo "RELEASED by $me" || echo "not held by $me (holder: '$(owner_of)')" ;;
  status) [ -d "$LOCK" ] && echo "held by '$(owner_of)' for $(age)s" || echo "free" ;;
  check)
    [ -d "$LOCK" ] || exit 0
    cur="$(owner_of)"; [ "$cur" = "${VOLOCAL_LOCK_OWNER:-}" ] && { touch "$LOCK/owner"; exit 0; }
    echo "DEVICE LOCKED by '$cur'. Run: scripts/device-lock.sh acquire <you> and export VOLOCAL_LOCK_OWNER=<you>" >&2; exit 1 ;;
  *) sed -n 2,7p "$0"; exit 1 ;;
esac
