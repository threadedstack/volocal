#!/usr/bin/env bash
# Parallel work lanes: one git worktree + branch per agent, integrated into main one at a time.
#   scripts/lane.sh create <name>      # worktree at ../volocal-lanes/<name> on branch lane/<name> from main, warm build cache
#   scripts/lane.sh integrate <name>   # rebase lane on main, then fast-forward main (serialized by a merge lock)
#   scripts/lane.sh remove <name>
set -euo pipefail
MAIN="$(git -C "$(dirname "$0")" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
LANES="$(dirname "$MAIN")/volocal-lanes"
cmd="${1:-}"; name="${2:-}"
[ -n "$name" ] || { sed -n 2,5p "$0"; exit 1; }
WT="$LANES/$name"
case "$cmd" in
  create)
    mkdir -p "$LANES"
    if [ ! -d "$WT" ]; then git -C "$MAIN" worktree add -q -B "lane/$name" "$WT" main; fi
    # Warm SPM checkouts/artifacts via APFS clones so the first build doesn't re-download llama.cpp etc.
    if [ -d "$MAIN/build/DerivedData/SourcePackages" ] && [ ! -d "$WT/build/DerivedData/SourcePackages" ]; then
      mkdir -p "$WT/build/DerivedData" && cp -cR "$MAIN/build/DerivedData/SourcePackages" "$WT/build/DerivedData/"
    fi
    for d in "$MAIN"/build/audio "$MAIN"/build/dev-models; do [ -d "$d" ] && mkdir -p "$WT/build" && cp -cR "$d" "$WT/build/" 2>/dev/null || true; done
    echo "$WT" ;;
  integrate)
    # A failed check blocks the merge, no matter which lane's change broke it (user: never merge over a failure).
    [ -s "$WT/build/failed-checks" ] && { echo "MERGE REFUSED: failing checks on the iPhone: $(tr '\n' ' ' < "$WT/build/failed-checks")- fix them in this lane and re-run"; exit 1; }
    # Nothing merges that has not passed review, or that changed after it (scripts/review.sh).
    (cd "$WT" && "$MAIN/scripts/review.sh" check) || { echo "MERGE REFUSED: lane/$name has no review pass for its current changes"; exit 1; }
    until mkdir "$MAIN/build/merge.lock" 2>/dev/null; do sleep 3; done
    trap 'rm -rf "$MAIN/build/merge.lock"' EXIT
    # A lane that already holds main (it merged main in) is fast-forwarded as it is: a rebase would replay its merges.
    git -C "$WT" merge-base --is-ancestor main HEAD || git -C "$WT" rebase main || { git -C "$WT" rebase --abort; echo "REBASE CONFLICT: resolve in $WT (git rebase main), re-validate, then integrate again"; exit 1; }
    git -C "$MAIN" merge --ff-only -q "lane/$name" || { echo "MERGE FAILED: main could not fast-forward to lane/$name (see git's message above); the lane is untouched"; exit 1; }
    echo "INTEGRATED lane/$name -> main @ $(git -C "$MAIN" rev-parse --short HEAD)"
    # Merged: free the lane's build output and Simulator (several GB each); runtimes and device support stay.
    rm -rf "$WT/build"; xcrun simctl shutdown "Volocal-$name" 2>/dev/null; xcrun simctl delete "Volocal-$name" 2>/dev/null; true ;;
  remove) [ -d "$WT" ] && (cd "$WT" && scripts/sim.sh delete) || true
    git -C "$MAIN" worktree remove --force "$WT" && git -C "$MAIN" branch -D "lane/$name" ;;
  *) sed -n 2,5p "$0"; exit 1 ;;
esac
