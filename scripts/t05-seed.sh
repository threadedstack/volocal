# Sourced by validation/t05-lookup.sh and t05-lookup-remote.sh (needs D, ROOT, EV, BASEKEY, TAG and ROUTE set). Leaves the five-week seed of
# scripts/fixtures/t05-seed.py on the phone with its summaries written, seeding and rolling it up only when it is not there; the caller erases it on exit,
# as validation/t03.sh does with its seeded rows.
t05_json() { python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));r=d.get('result',d);print(json.dumps(eval(sys.argv[2])))" "$1" "$2"; }
t05_ensure() {
  local f="$EV/$TAG-ensure.json" cal c turns
  $D cmd rollup_state > "$f" 2>&1
  [ "$(t05_json "$f" 'r.get("nothingDue") and any(s["level"]==2 for s in r["summaries"]) and any(s["level"]==3 for s in r["summaries"])')" = true ] && return 0
  cal="$(python3 -I - "$BASEKEY" "$ROUTE" <<'PY'
import json,sys
m=json.load(open("Volocal/Resources/context-calibration.json"))["models"].get(sys.argv[1],{})
print(int(m.get("noteChunkTokens") or 0) if sys.argv[2]=="local" else 0)
PY
)"
  if [ "$cal" = 0 ]; then
    $D cmd timeline_turn '{"text":"Today I walked for 40 minutes.","timeout":120}' 140 > "$EV/$TAG-warm.json" 2>&1
    for _ in $(seq 1 18); do
      $D cmd bg_wait '{"for":"idle","timeout":10}' 30 >/dev/null 2>&1
      $D cmd memory_state > "$f" 2>&1
      [ "$(t05_json "$f" 'r["notes"]')" -ge 1 ] 2>/dev/null && break
    done
    c="$(t05_json "$f" 'max([v for v in r["noteJob"]["c"].values() if v] or [0])')"
  else c="$cal"; fi
  [ "${c:-0}" -gt 0 ] || { echo "FAIL no capacity c is known for $BASEKEY"; return 1; }
  $D cmd timeline_erase >/dev/null; $D cmd reset_chat >/dev/null
  python3 -I "$ROOT/scripts/fixtures/t05-seed.py" seed "$c" "$ROUTE" > "$EV/$TAG-seed.json"
  local n i; n="$(python3 -I -c "import json;print(len(json.load(open('$EV/$TAG-seed.json'))))")"
  for i in $(seq 0 $((n-1))); do
    python3 -I -c "import json;print(json.dumps(json.load(open('$EV/$TAG-seed.json'))[$i]))" > "$ROOT/build/t05-seed-$TAG-$i.json"
    $D cmd timeline_seed "$(cat "$ROOT/build/t05-seed-$TAG-$i.json")" 300 > "$EV/$TAG-seed$i.json" 2>&1
  done
  # The jobs run in the breaks, between real turns, until nothing is due.
  t05_rollup_loop "$f"
}

# The roll-up jobs run in the breaks between real turns. The app's own state decides, not a clock: each round pokes the schedule, asks one more turn, and
# waits until the idle work has nothing running and nothing pending (as c04.sh waits on the note job); then the state is read. Done when nothing is due; a round
# that ends with the idle work idle, no summary more written and work still due is the failure (the job did not do what is due). $1 = the file the last
# rollup_state is written to.
t05_rollup_loop() {
  local f="$1" k=0 acc0 acc1 idle
  while :; do
    $D cmd rollup_state '{"poke":true}' > "$f" 2>&1
    [ "$(t05_json "$f" 'r["nothingDue"] and r["accepted"]>=1')" = true ] && return 0
    acc0="$(t05_json "$f" 'r["accepted"]')"
    k=$((k+1))
    $D cmd timeline_turn "{\"text\":\"Tell me one small thing about the number $((k+10)), in one short sentence.\",\"timeout\":120}" 140 >/dev/null 2>&1
    idle=false
    while [ "$idle" != true ]; do
      $D cmd bg_wait '{"for":"idle","timeout":10}' 30 > "$f.idle" 2>&1
      idle="$(t05_json "$f.idle" 'r["reached"]' 2>/dev/null)"
      [ "$idle" = true ] || [ "$idle" = false ] || { echo "FAIL the idle work's state could not be read: $(head -c 300 "$f.idle")"; return 1; }
    done
    $D cmd rollup_state > "$f" 2>&1
    [ "$(t05_json "$f" 'r["nothingDue"] and r["accepted"]>=1')" = true ] && return 0
    acc1="$(t05_json "$f" 'r["accepted"]')"
    [ "$acc1" != "$acc0" ] || { echo "FAIL the roll-up job is idle with work still due and no summary written in the round (accepted $acc1, due $(t05_json "$f" 'len(r["due"])'))"; return 1; }
  done
}
