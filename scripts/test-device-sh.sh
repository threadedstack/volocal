#!/usr/bin/env bash
# Mac-side unit checks for device.sh helpers (lock-state parse, timeout derivation).
cd "$(dirname "$0")/.."
fail=0
ck() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }
ck "locked fixture"   "$(scripts/device.sh lock-verdict scripts/fixtures/lockstate-locked.json)"   locked
ck "unlocked fixture" "$(scripts/device.sh lock-verdict scripts/fixtures/lockstate-unlocked.json)" unlocked
ck "garbage"          "$(echo '{}' > build/harness-tmp/x.json; scripts/device.sh lock-verdict build/harness-tmp/x.json)" unknown
ck "timeout arg"      "$(scripts/device.sh derive-timeout '{"timeout":90}' '')" 100
ck "seconds arg"      "$(scripts/device.sh derive-timeout '{"seconds":3,"intervalMs":100}' '')" 13
ck "ms arg"           "$(scripts/device.sh derive-timeout '{"ms":5000}' '')" 15
ck "sampleMs arg"     "$(scripts/device.sh derive-timeout '{"sampleMs":6000,"intervalMs":100}' '')" 16
ck "explicit third"   "$(scripts/device.sh derive-timeout '{}' 45)" 45
ck "default"          "$(scripts/device.sh derive-timeout '{}' '')" 30
exit $fail
