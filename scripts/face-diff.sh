#!/usr/bin/env bash
# F07 / R3-3: assertions over the frozen gallery captures (<mood>-<n>.png) with ImageMagick `compare -metric RMSE`.
#   scripts/face-diff.sh <dir> [floor-out-file]
# Thresholds derive from the measured noise floor (noise-a.png vs noise-b.png: the same pose captured twice with
# another mood in between), T = max(10 x floor, 0.0005) on the 0..1 normalized RMSE:
#   (1) every non-neutral mood differs from neutral-2 at intensity 3 by more than T;
#   (2) per mood that deviates from neutral: intensities 1/2/3 pairwise differ by more than T, and the
#       difference from neutral grows 1 < 2 < 3;
#   (3) every mood pair differs by at least T at intensity 2.
# Exit 0 when all hold; prints one PASS/FAIL line per assertion group and the offending pairs.
set -uo pipefail
DIR="${1:?usage: face-diff.sh <dir> [floor-out-file]}"; OUT="${2:-$DIR/noise-floor.txt}"
python3 -I - "$DIR" "$OUT" <<'PY'
import os, subprocess, sys, itertools
d, out = sys.argv[1], sys.argv[2]
def rmse(a, b):
    r = subprocess.run(["compare", "-metric", "RMSE", os.path.join(d, a), os.path.join(d, b), "null:"], capture_output=True, text=True)
    s = r.stderr.strip()
    if "(" not in s: sys.exit("FAIL compare %s %s: %s" % (a, b, s))
    return float(s.split("(")[1].rstrip(")"))
files = sorted(f[:-4] for f in os.listdir(d) if f.endswith(".png") and not f.startswith("noise"))
moods = sorted({f.rsplit("-", 1)[0] for f in files})
floor = rmse("noise-a.png", "noise-b.png") if os.path.exists(os.path.join(d, "noise-a.png")) else 0.0
T = max(10 * floor, 0.0005)
open(out, "w").write("noise_floor_rmse=%.6f\nthreshold=%.6f\n" % (floor, T))
print("noise floor %.6f  threshold T=%.6f  moods=%d images=%d" % (floor, T, len(moods), len(files)))
fail = 0
def need(m, n):
    global fail
    if "%s-%d" % (m, n) not in files: print("FAIL missing %s-%d.png" % (m, n)); fail = 1; return False
    return True
if "neutral" not in moods or not need("neutral", 2): sys.exit("FAIL no neutral reference")
base = "neutral-2.png"
dev = {}
bad = []
for m in moods:
    if m == "neutral": continue
    if not all(need(m, n) for n in (1, 2, 3)): continue
    ds = [rmse("%s-%d.png" % (m, n), base) for n in (1, 2, 3)]
    dev[m] = ds
    if ds[2] <= T: bad.append((m, ds[2]))
print(("PASS " if not bad else "FAIL ") + "(1) every non-neutral mood differs from neutral at intensity 3" + ("" if not bad else ": " + str(bad)))
fail |= bool(bad)
bad = []
for m, ds in dev.items():
    if ds[2] <= T: continue
    for i, j in ((1, 2), (1, 3), (2, 3)):
        if rmse("%s-%d.png" % (m, i), "%s-%d.png" % (m, j)) <= T: bad.append((m, "pair %d,%d" % (i, j)))
    if not (ds[0] < ds[1] < ds[2]): bad.append((m, "not monotonic %s" % [round(x, 5) for x in ds]))
print(("PASS " if not bad else "FAIL ") + "(2) intensities 1/2/3 pairwise distinct and monotonic from neutral" + ("" if not bad else ": " + str(bad)))
fail |= bool(bad)
bad = []
for a, b in itertools.combinations([m for m in moods if "%s-2" % m in files], 2):
    if rmse("%s-2.png" % a, "%s-2.png" % b) < T: bad.append((a, b))
print(("PASS " if not bad else "FAIL ") + "(3) every mood pair distinct at intensity 2" + ("" if not bad else ": " + str(bad)))
fail |= bool(bad)
sys.exit(fail)
PY
