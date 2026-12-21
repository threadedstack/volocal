#!/usr/bin/env bash
# F07: a contact sheet (rows = moods, columns = intensity 1/2/3) from the gallery captures. ImageMagick `montage`.
#   scripts/contact-sheet.sh <gallery-dir> <out.png>
set -euo pipefail
DIR="${1:?usage: contact-sheet.sh <gallery-dir> <out.png>}"; OUT="${2:?out.png}"
FILES=()
for f in "$DIR"/*-1.png; do
  m="$(basename "$f" -1.png)"
  for n in 1 2 3; do [ -f "$DIR/$m-$n.png" ] && FILES+=("$DIR/$m-$n.png"); done
done
[ "${#FILES[@]}" -gt 0 ] || { echo "no gallery images in $DIR" >&2; exit 1; }
magick montage "${FILES[@]}" -tile 9x -geometry 140x+4+4 -background black -label '%t' "$OUT"
echo "$OUT"
