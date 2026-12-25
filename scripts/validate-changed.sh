#!/usr/bin/env bash
# Run ONLY the validation/<name>.sh scripts whose dependency fingerprint changed since their last pass,
# then record passes. Scripts whose header has '# serial-audio' run one at a time; the rest run concurrently.
#   scripts/validate-changed.sh [name...]         # lane: device-tagged scripts on the iPhone; main: same as --gate. On the iPhone (device lock, VOLOCAL_LOCK_OWNER)
#   scripts/validate-changed.sh --sim [name...]   # `# target: sim` scripts in this worktree's Simulator (no lock)
#   scripts/validate-changed.sh --gate [name...]  # EVERY script not yet passed on the iPhone (wave gate, device lock)
# Names optionally restrict the run (still skipped if unchanged). Scripts call scripts/device.sh, which
# follows VOLOCAL_TARGET (set to sim here for --sim).
set -uo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
# On the main worktree the default is the wave gate: every changed check runs on the iPhone.
MAIN="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
mode=device; [ "$ROOT" = "$MAIN" ] && mode=gate
case "${1:-}" in --sim) mode=sim; shift ;; --gate) mode=gate; shift ;; esac
rec=(); [ $mode = sim ] && { rec=(--sim); export VOLOCAL_TARGET=sim; }
# Review first: an iPhone run in a lane needs the lane's changes to have passed review (scripts/review.sh).
[ $mode = device ] && { scripts/review.sh check || exit 1; }
stale=$(python3 scripts/checks.py stale validations --target $mode)
if [ $# -gt 0 ]; then want=" $* "; stale=$(for c in $stale; do n="${c#val:}"; [[ "$want" == *" $n "* || "$want" == *" ${n%%@*} "* ]] && echo "$c"; done)   # a per-model check is selected by its full name or by the script name
else
  # A check being repaired by its own fixer (listed in the main repo's build/held-checks) runs only when named
  # explicitly, so other reviews don't replay a known failure that isn't theirs.
  H="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')/build/held-checks"
  [ -f "$H" ] && stale=$(for c in $stale; do grep -qx "${c#val:}" "$H" && echo "HELD ${c#val:} (being fixed separately)" >&2 || echo "$c"; done)
fi
[ -z "$stale" ] && { echo "VALIDATION ($mode): nothing changed — all checks already passed at current code"; exit 0; }
# Keys that validation/scope.json leaves out of a `# per-model:` script do not exist: their old failures are dropped, and only those names (a failing
# check is never cleared by removing it some other way). No pruning when the list is empty or the command fails.
touch build/failed-checks
if excl="$(python3 scripts/checks.py excluded 2>/dev/null)" && [ -n "$excl" ]; then
  printf '%s\n' "$excl" > build/excluded-checks.tmp; grep -vxFf build/excluded-checks.tmp build/failed-checks > build/failed-checks.tmp2; [ $? -le 1 ] && mv build/failed-checks.tmp2 build/failed-checks; rm -f build/excluded-checks.tmp build/failed-checks.tmp2
fi
mkdir -p build/evidence/validation-runs
# An XCTest run ends the installed app; validations talk to the live app, so make sure it is running first.
scripts/device.sh ensure >&2 || { echo "VALIDATION: cannot launch the app on the device"; exit 1; }
conc=(); serial=()
for c in $stale; do n="${c#val:}"; grep -q '^# serial-audio' "validation/${n%%@*}.sh" && serial+=("$n") || conc+=("$n"); done
RC="$(mktemp -d)"
# Each script gets VALIDATION_BUDGET_S seconds (default 600); over = FAIL.
BUDGET="${VALIDATION_BUDGET_S:-600}"
run() { local t0=$SECONDS b="$BUDGET" arg=""; [[ "$1" == *@* ]] && arg="${1#*@}"; timeout -k 10 "$b" bash "validation/${1%%@*}.sh" $arg > "build/evidence/validation-runs/$1.log" 2>&1; local rc=$?
  [ $rc = 124 ] && echo "OVER BUDGET: exceeded ${b}s" >> "build/evidence/validation-runs/$1.log"
  # A shell that aborted on its own error (an unbound variable, a bad substitution, a command that does not exist) can still exit 0 when the script has
  # an EXIT trap: the exit code is not trusted when bash itself reported an error in the check's own file. Fail closed.
  if [ $rc = 0 ] && err="$(scripts/shell-errors.sh "${1%%@*}" "build/evidence/validation-runs/$1.log")" && [ -n "$err" ]; then
    rc=1; printf 'SHELL ERROR in the check (bash reported it; the exit code 0 is not trusted):\n%s\n' "$err" >> "build/evidence/validation-runs/$1.log"
  fi
  # A pass is recorded the moment the check finishes, so an interrupted session never loses it.
  [ $rc = 0 ] && python3 scripts/checks.py record ${rec[@]+"${rec[@]}"} "val:$1" >/dev/null
  echo $((SECONDS - t0)) > "$RC/$1.secs"; echo $rc > "$RC/$1"; }
for n in "${conc[@]:-}"; do [ -n "$n" ] && run "$n" & done
wait
for n in "${serial[@]:-}"; do [ -n "$n" ] && run "$n"; done
fail=0
for f in "$RC"/*; do n="$(basename "$f")"; case "$n" in *.secs) continue ;; esac; secs="$(cat "$RC/$n.secs" 2>/dev/null)s"
  # build/failed-checks (this worktree) lists every check whose latest iPhone run failed; lane.sh integrate refuses
  # to merge while it is non-empty, whoever "caused" the failure.
  touch build/failed-checks; grep -vx "$n" build/failed-checks > build/failed-checks.tmp || true; mv build/failed-checks.tmp build/failed-checks
  if [ "$(cat "$f")" = 0 ]; then python3 scripts/checks.py record ${rec[@]+"${rec[@]}"} "val:$n" >/dev/null; echo "PASS $n ($mode, $secs)"
  else [ $mode = sim ] || echo "$n" >> build/failed-checks; echo "FAIL $n ($secs, log: build/evidence/validation-runs/$n.log)"; tail -5 "build/evidence/validation-runs/$n.log" | sed 's/^/    /'; fail=1; fi
done
rm -rf "$RC"
exit $fail
