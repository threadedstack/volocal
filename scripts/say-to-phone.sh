#!/usr/bin/env bash
# Speaks <text> from the Mac speakers next to the phone (mic-tap / acoustic tests only).
# Usage: scripts/say-to-phone.sh "<text>" [say args...]
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 \"<text>\" [say args...]" >&2; exit 2; }
text="$1"; shift
# Mac quiet (user): build/MAC_QUIET in the main repo silences every Mac-speaker step; the phone's own audio runs on.
MAIN="$(git -C "$(dirname "$0")" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
[ -f "$MAIN/build/MAC_QUIET" ] && { echo "MAC QUIET: not speaking from the Mac" >&2; exit 0; }
exec say "$@" "$text"
