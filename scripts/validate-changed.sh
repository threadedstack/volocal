#!/usr/bin/env bash
# Run ONLY the validation/<name>.sh scripts whose dependency fingerprint changed since their last pass,
# against the currently installed build, then record passes. Needs the device lock (VOLOCAL_LOCK_OWNER).
# Scripts whose header has '# serial-audio' run one at a time; the rest run concurrently.
#   scripts/validate-changed.sh [name...]   # optionally restrict to these names (still skipped if unchanged)
set -uo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
stale=$(python3 scripts/checks.py stale validations)
if [ $# -gt 0 ]; then want=" $* "; stale=$(for c in $stale; do [[ "$want" == *" ${c#val:} "* ]] && echo "$c"; done); fi
[ -z "$stale" ] && { echo "VALIDATION: nothing changed — all checks already passed at current code"; exit 0; }
mkdir -p build/evidence/validation-runs
conc=(); serial=()
for c in $stale; do n="${c#val:}"; grep -q '^# serial-audio' "validation/$n.sh" && serial+=("$n") || conc+=("$n"); done
RC="$(mktemp -d)"
run() { bash "validation/$1.sh" > "build/evidence/validation-runs/$1.log" 2>&1; echo $? > "$RC/$1"; }
for n in "${conc[@]:-}"; do [ -n "$n" ] && run "$n" & done
wait
for n in "${serial[@]:-}"; do [ -n "$n" ] && run "$n"; done
fail=0
for f in "$RC"/*; do n="$(basename "$f")"
  if [ "$(cat "$f")" = 0 ]; then python3 scripts/checks.py record "val:$n" >/dev/null; echo "PASS $n"
  else echo "FAIL $n (log: build/evidence/validation-runs/$n.log)"; tail -5 "build/evidence/validation-runs/$n.log" | sed 's/^/    /'; fail=1; fi
done
rm -rf "$RC"
exit $fail
