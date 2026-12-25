# Sourced by validation/c01.sh and by every check that reads the bundled C01 calibration (validation/c02*.sh). Needs ROOT and D (scripts/device.sh).
#
#   c01_install_record <build identity>        writes build/c01-installed.identity: the installed build's whole-.app identity, this lane's review
#                                              fingerprint, and the SHA-256 of Volocal/Resources/context-calibration.json as bundled in that build
#   c01_require_install [calibration]          FAILs (exit 1) unless the phone still runs the recorded build and this lane's fingerprint is the
#                                              recorded one; with the argument `calibration` it also FAILs unless the calibration file is the one that
#                                              was bundled ("reinstall": bash validation/c01.sh 0-install)
c01_calibration_sha() { shasum -a 256 < "$ROOT/Volocal/Resources/context-calibration.json" | cut -d' ' -f1; }
C01_IDENT="$ROOT/build/c01-installed.identity"
c01_phone_identity() { $D cmd build_identity 2>/dev/null | python3 -I -c "import json,sys;d=json.load(sys.stdin);print(d.get('result',d)['sha256'])" 2>/dev/null; }
c01_install_record() { printf '%s %s %s\n' "$1" "$(scripts/review.sh fingerprint)" "$(c01_calibration_sha)" > "$C01_IDENT"; }
c01_require_install() {
  local want wantfp wantcal phone
  $D ensure >/dev/null 2>&1
  phone="$(c01_phone_identity)"
  read -r want wantfp wantcal < "$C01_IDENT" 2>/dev/null || want=""
  { [ -n "$want" ] && [ "$phone" = "$want" ] && [ "$(scripts/review.sh fingerprint)" = "$wantfp" ]; } \
    || { echo "FAIL the phone does not run this lane's current build: run c01@0-install first (phone ${phone:0:12}, installed by 0-install ${want:0:12})"; exit 1; }
  if [ "${1:-}" = calibration ] && [ "$(c01_calibration_sha)" != "$wantcal" ]; then
    echo "FAIL the calibration file bundled in the installed build is not the one in the tree (installed ${wantcal:0:12}, tree $(c01_calibration_sha | cut -c1-12)): reinstall with bash validation/c01.sh 0-install"; exit 1
  fi
}
