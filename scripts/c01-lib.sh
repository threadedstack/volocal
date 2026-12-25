# Shared by validation/c01-mechanism.sh and validation/c01-baseline.sh (sourced). Needs ROOT, EV and D set.
# One model per invocation, named by its key in Volocal/Resources/model-catalog.json (scripts/c01-model.py --list).
c01_resolve() {   # $1 = key
  KEY="${1:-}"
  [ -n "$KEY" ] || { echo "usage: $0 <model key>; keys:"; python3 -I scripts/c01-model.py --list | sed 's/^/  /'; exit 2; }
  read -r FILE ROLE KIND PART < <(python3 -I scripts/c01-model.py "$KEY") || exit 2
  BASEKEY="${KEY%+override}"
}
# Fails, naming the model, when its catalog file is not on the phone.
c01_require_installed() {
  $D cmd ctx_models > "$EV/$KEY-installed.json" 2>&1
  python3 -I - "$EV/$KEY-installed.json" "$FILE" <<'PY' || { echo "FAIL model $FILE ($KEY) is not on the phone (or its projector is missing); download it first"; exit 1; }
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
e=[m for m in r["models"] if m["file"]==sys.argv[2]]
sys.exit(0 if e and e[0]["installed"] and e[0]["projector"] in (None, True) else 1)
PY
}
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
try: ok=bool(eval(sys.argv[2]))
except Exception as e: ok=False; print("  (eval error: %s)" % e)
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
