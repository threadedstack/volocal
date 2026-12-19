#!/usr/bin/env bash
# Registry completeness: every interactive SwiftUI control (Button/TextField/SecureField/Toggle/
# Slider/Stepper/Picker) in app UI source must be declared with .harnessControl(id:...) so the
# harness `ui_action`/`ui_set_text` can drive it. Counted per file.
cd "$(dirname "$0")/.."
fail=0
while IFS= read -r f; do
  controls=$(grep -cE "(^|[^A-Za-z.])(Button|TextField|SecureField|Toggle|Slider|Stepper|Picker)[ ({]" "$f" || true)
  declared=$(grep -c "harnessControl(id:" "$f" || true)
  if [ "$controls" -gt "$declared" ]; then
    echo "LINT FAIL: $f has $controls controls but $declared .harnessControl declarations"; fail=1
  fi
done < <(grep -rlE "Button|TextField|SecureField|Toggle|Slider|Stepper|Picker" Volocal --include='*.swift' | grep -v "Volocal/Debug/")
[ $fail -eq 0 ] && echo "lint-controls OK"
exit $fail
