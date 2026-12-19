#!/usr/bin/env bash
# Self-test for scan-controls.py: the ok fixture passes with every control found; the bad fixture
# fails with each violation class reported (undeclared Slider/Picker/onTapGesture, orphan, duplicate).
cd "$(dirname "$0")/.."
fail=0
out=$(SCAN_ROOT=scripts/fixtures/controls/ok python3 -I scripts/scan-controls.py) || { echo "FAIL: ok fixture rejected: $out"; fail=1; }
for id in a.x a.t a.toggle a.menu; do echo "$out" | grep -q "$id" || { echo "FAIL: ok fixture missing $id"; fail=1; }; done
out=$(SCAN_ROOT=scripts/fixtures/controls/bad python3 -I scripts/scan-controls.py) && { echo "FAIL: bad fixture accepted"; fail=1; }
for pat in "Slider has no" "Picker has no" "onTapGesture has no" "orphan .harnessControl" "duplicate id 'b.ok'"; do
  echo "$out" | grep -q "$pat" || { echo "FAIL: bad fixture did not report: $pat"; fail=1; }
done
echo "$out"
[ $fail -eq 0 ] && echo "test-scan-controls OK"
exit $fail
