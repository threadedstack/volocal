#!/usr/bin/env bash
# Builds a 16 kHz mono AIFF of <text> (macOS `say`) for the harness `inject_audio` command.
# Usage: scripts/make-utterance.sh "<text>" [--gap-ms N] [--out PATH]
#   --rate WPM  speaking rate (say -r); slower is clearer for the recogniser
#   --gap-ms N  pad N ms of silence before and after (via ffmpeg adelay/apad)
# Prints the output path (default build/utterances/<slug>.aiff).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -ge 1 ] || { echo "usage: $0 \"<text>\" [--gap-ms N] [--out PATH]" >&2; exit 2; }
text="$1"; shift
gap=0; out=""; rate=""
while [ $# -gt 0 ]; do
  case "$1" in
    --gap-ms) gap="$2"; shift 2 ;;
    --out) out="$2"; shift 2 ;;
    --rate) rate="$2"; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
slug=$(printf '%s' "$text" | tr -cs 'A-Za-z0-9' '-' | cut -c1-40)
mkdir -p "$ROOT/build/utterances"
[ -n "$out" ] || out="$ROOT/build/utterances/$slug.aiff"
raw="$(mktemp -t utt).aiff"
say ${rate:+-r "$rate"} -o "$raw" --data-format=BEI16@16000 "$text"
if [ "$gap" -gt 0 ]; then
  command -v ffmpeg >/dev/null || brew install ffmpeg
  secs=$(awk "BEGIN{printf \"%.3f\", $gap/1000}")
  ffmpeg -y -loglevel error -i "$raw" -af "adelay=${gap}|${gap},apad=pad_dur=${secs}" -ar 16000 -ac 1 -c:a pcm_s16be -f aiff "$out"
else
  cp "$raw" "$out"
fi
rm -f "$raw"
echo "$out"
