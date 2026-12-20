#!/usr/bin/env bash
# Run ONLY the XCTest suites whose dependency fingerprint changed since their last pass, on the iPhone,
# then record each passing suite. Needs the device lock (VOLOCAL_LOCK_OWNER) like device.sh test.
#   scripts/test-changed.sh            # stale suites only
#   scripts/test-changed.sh --all      # force every suite (e.g. after a toolchain/package change)
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
if [ "${1:-}" = "--all" ]; then rm -f validation/passes/test_*.fp; fi
stale=$(python3 scripts/checks.py stale tests)
if [ -z "$stale" ]; then echo "TESTS: nothing changed — all suites already passed at current code"; exit 0; fi
args=(); for c in $stale; do args+=("-only-testing:VolocalTests/${c#test:}"); done
echo "TESTS: running $(echo "$stale" | wc -l | tr -d ' ') changed suite(s): $(echo $stale | sed 's/test://g')"
set +e; scripts/device.sh test "${args[@]}"; rc=$?; set -e
log="$ROOT/build/logs/test.log"
passed=(); failed=()
for c in $stale; do s="${c#test:}"
  if grep -qE "Test Suite '$s' passed" "$log"; then passed+=("$c")
  else failed+=("$s"); fi
done
[ ${#passed[@]} -gt 0 ] && python3 scripts/checks.py record "${passed[@]}" >/dev/null
echo "TESTS: passed+recorded: ${#passed[@]}  failed/not-run: ${failed[*]:-none}"
[ ${#failed[@]} -eq 0 ] && [ $rc -eq 0 ]
