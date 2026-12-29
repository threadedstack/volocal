#!/usr/bin/env bash
# Prints the lines of a validation log where bash itself reported an error in the check's own file: `validation/<name>.sh: line N: <message>`
# (unbound variable, command not found, bad substitution, syntax error ...). Job-status lines (`... Terminated`, `Killed`, `Done`, `Exit N`) are not errors.
# Used by scripts/validate-changed.sh to fail a check whose shell aborted but exited 0 (an EXIT trap overrides the status).
#   scripts/shell-errors.sh <script name without .sh> <log file>
name="$1"; log="$2"
grep -E "^validation/${name}\\.sh: line [0-9]+: " "$log" 2>/dev/null | grep -Ev ": line [0-9]+: +[0-9]+ +(Terminated|Killed|Done|Exit|Running|Stopped)" || true
