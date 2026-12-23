#!/usr/bin/env bash
# UserPromptSubmit hook: puts the working rules in front of every user message (CLAUDE.md "How to take a message").
prompt="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("prompt",""))' 2>/dev/null)"
case "$prompt" in
  *\?*) echo "RULE: this message asks a question. Answer every question in text first, with NO tool calls. Use tools only for what the message explicitly tells you to do." ;;
esac
echo "RULE: do exactly what this message says, nothing more. Order of work: code -> adversarial review -> fix -> tests and iPhone check once (scripts/review.sh). Independent items run in parallel agents. No merge for an hour = one-line status and re-split."
