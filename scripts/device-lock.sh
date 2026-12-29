#!/usr/bin/env bash
# Exclusive iPhone lock shared by parallel agents (all worktrees use the main repo's lock dir).
#   scripts/device-lock.sh acquire <owner> [waitSeconds=7200]   # blocks until held
#   scripts/device-lock.sh release <owner>
#   scripts/device-lock.sh status
#   scripts/device-lock.sh check            # exit 1 if held by someone other than $VOLOCAL_LOCK_OWNER
# A lock is broken by a waiter after 10 min without a heartbeat (every device.sh command refreshes it), or after
# 40 min total hold while others wait (above the 30-min validation budget, so a real run is never cut): hold the phone only for short runs, never while writing code.
# Waiters queue FIFO (build/device.queue, "owner pid" per line, dead pids skipped), so a released lock
# goes to the longest waiter instead of whoever polls first.
# The holder's heartbeat is refreshed every 60 s by a background process started with the lock and ended by release, a change of owner, or the max hold,
# so a check that runs a long command without calling device.sh keeps the lock (the stale rule itself is unchanged: a holder that is gone still lapses).
set -euo pipefail
MAIN="$(git -C "$(dirname "$0")" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
LOCK="$MAIN/build/device.lock"
STALE=600; MAXHOLD=2400
mkdir -p "$MAIN/build"

QUEUE="$MAIN/build/device.queue"
# A queue edit takes milliseconds; a .lk older than 30 s was left by a killed process, so clear it.
qedit() { until mkdir "$QUEUE.lk" 2>/dev/null; do
    [ $(( $(date +%s) - $(stat -f %m "$QUEUE.lk" 2>/dev/null || date +%s) )) -gt 30 ] && rmdir "$QUEUE.lk" 2>/dev/null; sleep 0.2; done
  "$@"; rmdir "$QUEUE.lk"; }
# Reviews (verify-*) join ahead of builder runs: a review run is what merges an item. The order lives in the
# file itself, so waiters running older copies of this script (lane worktrees) agree on the same head.
qjoin() { grep -q "^$1 " "$QUEUE" 2>/dev/null && return 0; touch "$QUEUE"
  if [[ "$1" == verify-* ]]; then { grep '^verify-' "$QUEUE"; echo "$1 $2"; grep -v '^verify-' "$QUEUE"; } > "$QUEUE.tmp" || true; mv "$QUEUE.tmp" "$QUEUE"
  else echo "$1 $2" >> "$QUEUE"; fi; }
qleave() { [ -f "$QUEUE" ] && { grep -v "^$1 " "$QUEUE" > "$QUEUE.tmp" || true; mv "$QUEUE.tmp" "$QUEUE"; }; return 0; }
qhead() { while read -r o p; do kill -0 "$p" 2>/dev/null && { echo "$o"; return; }; done < "$QUEUE" 2>/dev/null; echo ""; }
owner_of() { cat "$LOCK/owner" 2>/dev/null || echo ""; }
# Refreshes the owner's heartbeat while `me` holds the lock and the hold is under MAXHOLD; its pid is kept in the lock so release ends it.
refresher() { local me="$1"
  ( exec >/dev/null 2>&1 </dev/null
    while [ "$(owner_of)" = "$me" ] && [ $(( $(date +%s) - $(cat "$LOCK/since" 2>/dev/null || date +%s) )) -lt "$MAXHOLD" ]; do touch "$LOCK/owner"; sleep 60; done ) &
  echo $! > "$LOCK/refresher"; disown 2>/dev/null || true; }
age() { echo $(( $(date +%s) - $(stat -f %m "$LOCK/owner" 2>/dev/null || date +%s) )); }

case "${1:-}" in
  acquire)
    me="${2:?owner}"; wait="${3:-7200}"; deadline=$((SECONDS + wait))
    # The reviewer's run on the rebased lane is the iPhone proof (user: phone only at review), so a
    # post-merge gate never takes the phone. Gate agents: report "proved at review" and stop.
    case "$me" in gate-*) echo "NO PHONE FOR GATES: the item was proved on the iPhone at review after rebase; nothing to run"; exit 3 ;; esac
    if [ "$(owner_of)" = "$me" ]; then touch "$LOCK/owner"; echo "LOCKED by $me (refreshed)"; exit 0; fi
    qedit qjoin "$me" "$$"
    trap 'qedit qleave "$me"' EXIT
    while :; do
      head="$(qhead)"
      if { [ -z "$head" ] || [ "$head" = "$me" ]; } && mkdir "$LOCK" 2>/dev/null; then
        echo "$me" > "$LOCK/owner"; date +%s > "$LOCK/since"; refresher "$me"; echo "LOCKED by $me"; exit 0
      fi
      cur="$(owner_of)"
      if [ "$(age)" -gt "$STALE" ]; then echo "breaking stale lock held by '$cur'" >&2; rm -rf "$LOCK"; continue; fi
      held=$(( $(date +%s) - $(cat "$LOCK/since" 2>/dev/null || date +%s) ))
      if [ "$held" -gt "$MAXHOLD" ]; then echo "breaking lock held by '$cur' for ${held}s (max ${MAXHOLD}s)" >&2; rm -rf "$LOCK"; continue; fi
      [ $SECONDS -ge $deadline ] && { echo "TIMEOUT waiting for device lock (held by '$cur')"; exit 1; }
      sleep 3
    done ;;
  release)
    me="${2:?owner}"; [ "$(owner_of)" = "$me" ] && { kill "$(cat "$LOCK/refresher" 2>/dev/null)" 2>/dev/null; rm -rf "$LOCK"; } && echo "RELEASED by $me" || echo "not held by $me (holder: '$(owner_of)')" ;;
  status) [ -d "$LOCK" ] && echo "held by '$(owner_of)' for $(age)s" || echo "free"
    [ -s "$QUEUE" ] && { echo "queue:"; sed 's/^/  /' "$QUEUE"; } ; true ;;
  check)
    [ "${VOLOCAL_TARGET:-device}" = "sim" ] && exit 0   # Simulator runs never touch the iPhone
    [ -d "$LOCK" ] || exit 0
    cur="$(owner_of)"; [ "$cur" = "${VOLOCAL_LOCK_OWNER:-}" ] && { touch "$LOCK/owner"; exit 0; }
    echo "DEVICE LOCKED by '$cur'. Run: scripts/device-lock.sh acquire <you> and export VOLOCAL_LOCK_OWNER=<you>" >&2; exit 1 ;;
  *) sed -n 2,7p "$0"; exit 1 ;;
esac
