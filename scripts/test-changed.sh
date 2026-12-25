#!/usr/bin/env bash
# Run ONLY the XCTest suites whose dependency fingerprint changed since their last pass, then record each
# passing suite (scripts/checks.py).
#   scripts/test-changed.sh            # in a lane: device-tagged suites on the iPhone; on main: same as --gate. On the iPhone (needs the device lock, VOLOCAL_LOCK_OWNER)
#   scripts/test-changed.sh --sim      # sim-tagged suites, in this worktree's own Simulator (no lock)
#   scripts/test-changed.sh --gate     # EVERY suite not yet passed on the iPhone at current code (wave gate, device lock)
#   scripts/test-changed.sh --all      # forget iPhone passes first, then run as default (toolchain/package change)
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
# On the main worktree the default is the wave gate: every changed check runs on the iPhone.
MAIN="$(git worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
mode=device; [ "$ROOT" = "$MAIN" ] && mode=gate
case "${1:-}" in --sim) mode=sim ;; --gate) mode=gate ;; --all) rm -f validation/passes/test_*.fp ;; esac
# Review first: an iPhone run in a lane needs the lane's changes to have passed review (scripts/review.sh).
[ $mode = device ] && { scripts/review.sh check || exit 1; }
stale=$(python3 scripts/checks.py stale tests --target $mode)
where="the iPhone"; rec=(); [ $mode = sim ] && { where="the Simulator"; rec=(--sim); export VOLOCAL_TARGET=sim; }
if [ -z "$stale" ]; then echo "TESTS ($mode): nothing changed; all suites already passed at current code"; exit 0; fi
args=(); for c in $stale; do args+=("-only-testing:VolocalTests/${c#test:}"); done
echo "TESTS ($mode): running $(echo "$stale" | wc -l | tr -d ' ') changed suite(s) on $where: $(echo $stale | sed 's/test://g')"
rm -f "$ROOT/build/logs/test.log"   # never read a previous run's log
# Hard time budget for the whole run (build + tests): TEST_BUDGET_S seconds, default 900. Over budget = FAIL.
set +e; timeout -k 10 "${TEST_BUDGET_S:-900}" scripts/device.sh test "${args[@]}"; rc=$?; set -e
[ $rc = 124 ] && echo "TESTS ($mode): OVER BUDGET (${TEST_BUDGET_S:-900}s)"
log="$ROOT/build/logs/test.log"
# A failing suite does not throw away the suites that passed in the same run: each passing suite is recorded.
[ -s "$log" ] || { echo "TESTS: no test log produced, nothing recorded"; exit 1; }
passed=(); failed=()
for c in $stale; do s="${c#test:}"
  # A test that crashes the host leaves "started" with no result; xcodebuild restarts the host and the suite still prints "passed".
  started=$(grep -cE "Test Case '-\[[A-Za-z_]+\.$s [^]]+\]' started" "$log" || true)
  ended=$(grep -cE "Test Case '-\[[A-Za-z_]+\.$s [^]]+\]' (passed|failed)" "$log" || true)
  if grep -qE "Test Suite '$s' passed" "$log" && [ "$started" = "$ended" ]; then passed+=("$c")
  else failed+=("$s"); [ "$started" = "$ended" ] || echo "TESTS ($mode): $s crashed in $((started-ended)) test(s)"; fi
done
[ ${#passed[@]} -gt 0 ] && python3 scripts/checks.py record ${rec[@]+"${rec[@]}"} "${passed[@]}" >/dev/null
if [ $mode != sim ]; then touch build/failed-checks; grep -v '^test:' build/failed-checks > build/failed-checks.tmp || true; mv build/failed-checks.tmp build/failed-checks
  for s in ${failed[@]+"${failed[@]}"}; do echo "test:$s" >> build/failed-checks; done; fi
echo "TESTS ($mode): passed+recorded: ${#passed[@]}  failed/not-run: ${failed[*]:-none}"
[ ${#failed[@]} -eq 0 ] && [ $rc -eq 0 ]
