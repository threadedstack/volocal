#!/usr/bin/env bash
# Vision test images (Track V, plan "Shared facts"): drawn with ImageMagick into VolocalTests/Resources/vision/.
# Deterministic content the model must name: a red circle, the word STOP, a blue square.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="$ROOT/VolocalTests/Resources/vision"; mkdir -p "$OUT"
command -v magick >/dev/null || brew install imagemagick
magick -size 512x512 xc:white -fill '#e01010' -draw 'circle 256,256 256,60' "$OUT/red-circle.png"
magick -size 512x512 xc:white -fill black -font '/System/Library/Fonts/Supplemental/Arial Bold.ttf' -pointsize 190 -gravity center -annotate +0+0 'STOP' "$OUT/stop-text.png"
magick -size 512x512 xc:white -fill '#1030e0' -draw 'rectangle 96,96 416,416' "$OUT/blue-square.png"
ls -la "$OUT"
