#!/usr/bin/env bash
# Speaks <text> from the Mac speakers next to the phone (mic-tap / acoustic tests only).
# Usage: scripts/say-to-phone.sh "<text>" [say args...]
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 \"<text>\" [say args...]" >&2; exit 2; }
text="$1"; shift
exec say "$@" "$text"
