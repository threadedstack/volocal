#!/usr/bin/env bash
# F07 on-device validation: open_gallery shows the full-screen gallery (33 tiles, preview, intensity control, Play
# all); gallery_cycle captures every mood x intensity frozen (99 PNGs + noise-floor pair); face-diff.sh asserts the
# images differ from neutral, by intensity (monotonic) and pairwise; contact sheet built; log `[gallery] done count=99`.
# covers: Volocal/Settings/MoodGalleryView.swift Volocal/Debug/HarnessCommandsGallery.swift Volocal/Face scripts/face-diff.sh scripts/contact-sheet.sh
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/F07/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/F07"; mkdir -p "$EV"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
ui() { c "$1" ui_action "{\"id\":\"$2\"}"; sleep 0.6; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
# The checks below look at the bare face: overlays at their defaults (off), whatever the phone was left with.
c 00-defaults1 set_setting '{"key":"face.transcript","value":false}'
c 00-defaults2 set_setting '{"key":"face.metricsOverlay","value":false}'

c 01-open open_gallery '{}' 30
st 01-state
ck "$EV/01-state.json" 'r["gallery"]["presented"]==True and r["gallery"]["moodCount"]==33 and r["gallery"]["intensity"]==2' "open_gallery presents the gallery with all 33 moods"
$D shot F07-gallery >/dev/null && cp build/evidence/F07-gallery.png "$EV/F07-gallery.png"

# Tap a tile and an intensity: the preview follows; the live face does not.
ui 02-tile gallery.tile.angry
ui 02-int gallery.intensity.3
st 02-state
ck "$EV/02-state.json" 'r["gallery"]["selected"]=="angry" and r["gallery"]["intensity"]==3 and r["face"]["mood"]!="angry"' "tile + intensity select the preview; live face untouched"
$D shot F07-preview >/dev/null && cp build/evidence/F07-preview.png "$EV/F07-preview.png"
ui 03-play gallery.playAll
sleep 4
st 03-state
ck "$EV/03-state.json" 'r["gallery"]["playing"]==True' "Play all is running"
ui 03-stop gallery.playAll
ui 03-done gallery.done
st 03-closed
ck "$EV/03-closed.json" 'r["gallery"]["presented"]==False and r["gallery"]["playing"]==False' "Done closes the gallery and stops playback"

# Frozen capture of every mood x intensity (+ the noise-floor pair).
c 04-cycle gallery_cycle '{"intensities":[1,2,3],"dwellMs":600,"noiseFloor":true}' 900
ck "$EV/04-cycle.json" 'r["count"]==99' "gallery_cycle captured 99 images"
rm -rf "$EV/gallery"
$D pull "Documents/harness/outbox/gallery" "$EV/gallery" >/dev/null 2>&1 || { echo "FAIL pull gallery"; fail=1; }
[ "$(ls "$EV/gallery"/*-[123].png 2>/dev/null | wc -l | tr -d ' ')" = "99" ] && echo "PASS 99 PNGs pulled" || { echo "FAIL expected 99 PNGs"; fail=1; }
scripts/face-diff.sh "$EV/gallery" "$EV/F07-noise-floor.txt" | tee "$EV/face-diff.txt"
[ "${PIPESTATUS[0]}" = 0 ] || fail=1
scripts/contact-sheet.sh "$EV/gallery" "$EV/F07-contact-sheet.png" >/dev/null || fail=1

$D logpull f07logs > /dev/null 2>&1
LOG=$(ls -t build/evidence/f07logs/*.log 2>/dev/null | head -1)
grep -q "\[gallery\] done count=99" "$LOG" && echo "PASS log: [gallery] done count=99" || { echo "FAIL log line"; fail=1; }
rm -rf "$EV/gallery"/noise-*.png.tmp 2>/dev/null
exit $fail
