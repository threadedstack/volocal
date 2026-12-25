#!/usr/bin/env bash
# Review gate: a lane's code goes through an adversarial review BEFORE its tests and iPhone checks run.
#   scripts/review.sh pass "<who reviewed, verdict>"   # record that the lane's current changes passed review
#   scripts/review.sh check                            # exit 0 when the current changes are the reviewed ones
#   scripts/review.sh fingerprint
# The fingerprint covers every file the lane changed against main (tracked and untracked), except what a run
# itself writes: recorded passes, evidence, build output and the C01 calibration file (a measurement record written by the reviewed C01 mech check
# from phone evidence; validation/c01-calibration.sh fails when it disagrees with that evidence). Any later edit needs a new review.
# test-changed.sh, validate-changed.sh (iPhone runs in a lane) and lane.sh integrate refuse without it.
set -uo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
MAIN="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
MARK="$ROOT/build/review-passed"
fingerprint() {
  local base; base="$(git merge-base HEAD main)"
  { git diff --name-only "$base"; git ls-files --others --exclude-standard; } | sort -u \
    | grep -v -e '^validation/passes/' -e '^docs/ai/evidence/' -e '^build/' -e '^Volocal.xcodeproj/' -e '^Volocal/Resources/context-calibration.json$' \
    | while IFS= read -r f; do if [ -f "$f" ]; then printf '%s %s\n' "$f" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"; else printf '%s deleted\n' "$f"; fi; done \
    | shasum -a 256 | cut -d' ' -f1
}
case "${1:-}" in
  fingerprint) fingerprint ;;
  pass)
    [ -n "${2:-}" ] || { echo "usage: scripts/review.sh pass \"<who reviewed, verdict>\""; exit 1; }
    mkdir -p "$ROOT/build"; printf '%s\n%s\n%s\n' "$(fingerprint)" "$(date '+%Y-%m-%d %H:%M')" "$2" > "$MARK"
    echo "REVIEW RECORDED for $(git rev-parse --abbrev-ref HEAD)" ;;
  check)
    # Main holds only integrated lanes, each reviewed before it merged.
    [ "$ROOT" = "$MAIN" ] && exit 0
    if [ -f "$MARK" ] && [ "$(head -1 "$MARK")" = "$(fingerprint)" ]; then exit 0; fi
    echo "REFUSED: these changes have not passed an adversarial review (or changed since they did)."
    echo "Order: code -> adversarial review -> fix -> re-review -> scripts/review.sh pass \"...\" -> tests and iPhone checks, once."
    exit 1 ;;
  *) sed -n 2,5p "$0"; exit 1 ;;
esac
