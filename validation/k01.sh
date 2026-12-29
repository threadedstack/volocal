#!/usr/bin/env bash
# covers: Volocal/Tools/KnowledgeTool.swift Volocal/Knowledge/BraveSearch.swift Volocal/Knowledge/PassageSplitter.swift Volocal/App/NetworkGate.swift Volocal/Debug/HarnessCommandsKnowledge.swift docs/ai/evidence/K01/calibration.json scripts/knowledge/brave-stub.py
# serial-audio
# K01 on-device validation (the knowledge_search tool and its web source). `knowledge_run` runs the tool without a spoken turn.
# Against the stand-in server (scripts/knowledge/brave-stub.py): a match, no match, each cause of "web unreachable" (a bad key, a used-up quota, a
# server error, an unreadable body, a reply slower than the timeout), a phone that is offline, and no key. With no pack installed every unreachable
# case ends in the error line. With the real key from ~/.config/tdsk: one live question returns `web` with the answer first, and a question about
# something that does not exist returns an empty `web` list. The key is never printed and never written into the repo.
# Evidence -> docs/ai/evidence/K01/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/K01/run"; mkdir -p "$EV" "$ROOT/build/evidence"; rm -f "${EV:?}"/*.json
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d) if isinstance(d,dict) else d
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }

PORT=8787; STUB_PID=""
# The phone reaches the Mac by its tailnet address; the Simulator by localhost.
if [ "${VOLOCAL_TARGET:-device}" = "sim" ]; then HOST=127.0.0.1; else HOST=100.119.72.125; fi
BASE="http://$HOST:$PORT/res/v1/llm/context"
stubget() { curl -s --max-time 5 "http://127.0.0.1:$PORT$1"; }
realkey() { python3 -I - <<'PY'
import glob, json, os, re
for f in sorted(glob.glob(os.path.expanduser("~/.config/tdsk/*.yaml"))):
    m = re.search(r"^\s*(BRAVE[A-Z_]*)\s*:\s*['\"]?([^'\"\s#]+)", open(f).read(), re.M)
    if m: print(json.dumps({"key": m.group(2)})); break
PY
}
KEY0=""
# The key the phone had before this run is put back: the real key when one was set, none when none was.
restore() {
  c 99-net set_network '{"offline":false}'
  if [ -z "$KEY0" ]; then :   # the key was never read (the run stopped before): it is left alone
  elif [ "$KEY0" = "True" ]; then
    K=$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]) if sys.argv[1] else {}; print(json.dumps({"key":d.get("key",""),"web":""}))' "$(realkey)")
    c 99-key knowledge_run "$K"
  else c 99-key knowledge_run '{"key":"","web":""}'; fi
  rm -f "$ROOT"/build/harness-tmp/*.json
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null
}
trap restore EXIT

python3 -I scripts/knowledge/brave-stub.py --port $PORT & STUB_PID=$!
for i in $(seq 1 20); do stubget /_count >/dev/null && break; sleep 0.25; done
stubget /_count >/dev/null || { echo "FAIL the stand-in server did not start"; exit 1; }

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-net set_network '{"offline":false,"reset":true}'
# Stand-in key and address; a run: the stub reports what it was sent.
run() { local n="$1" mode="$2" q="${3:-How tall is Mount Everest?}"; stubget "/_mode/$mode" >/dev/null; stubget /_reset >/dev/null
  c "$n" knowledge_run "$(python3 -I -c 'import json,sys; print(json.dumps({"query":sys.argv[1]}))' "$q")" 60; stubget /_count > "$EV/$n-stub.json"; }
c 00-key0 knowledge_run '{}'
KEY0=$(python3 -I -c 'import json; d=json.load(open("'"$EV"'/00-key0.json")); print(d.get("result",d)["keySet"])')
c 01-setup knowledge_run "{\"key\":\"stand-in-key\",\"web\":\"$BASE\"}"
ck "$EV/01-setup.json" 'r["keySet"] and r["endpointOverridden"]' "the key is set and the web address points at the stand-in"

# 1. A match: web, the passage that answers, the page that does not answer is under the cut.
run 02-match match
ck "$EV/02-match.json" 'r["kind"]=="ok" and r["text"].startswith("{\"source\": \"web\", \"results\": [{\"title\": \"Mount Everest\", \"text\": \"Mount Everest is Earth") and "8,848.86" in r["text"] and r["text"].count("\"title\"")==1 and r["webAttempts"]==1' "a match returns web with the one passage that answers; the unrelated page is under the cut"
ck "$EV/02-match-stub.json" 'r["requests"]==1 and r["tokenSeen"] and r["params"]=={"context_threshold_mode":"strict","maximum_number_of_urls":"3"} and r["lastQuery"]=="How tall is Mount Everest?"' "the request carried the question, the strict threshold, 3 pages and the key"
# 2. No match: web works, an empty list, no fall-through to the packs.
for m in empty unrelated; do
  run 03-$m $m
  ck "$EV/03-$m.json" 'r["kind"]=="ok" and r["text"]=="{\"source\": \"web\", \"results\": []}"' "web works and nothing is useful ($m): web with an empty list"
done
# 3. Unreachable, each cause: the error line (no pack is installed).
for m in s401 s429 s500 garbage; do
  run 04-$m $m
  ck "$EV/04-$m.json" 'r["kind"]=="error" and r["text"]=='"'"'{"error": "no connection, no offline knowledge installed"}'"'"'' "unreachable ($m): the packs are asked, none installed: the error line"
  ck "$EV/04-$m-stub.json" 'r["requests"]==1' "the web was asked once ($m)"
done
# 4. A reply slower than the timeout falls back within it.
run 05-slow slow
ck "$EV/05-slow.json" 'r["text"]=='"'"'{"error": "no connection, no offline knowledge installed"}'"'"' and r["ms"]<3000' "a slow reply falls back within the 2 s timeout"
# 5. Offline: no attempt is made.
c 06-cut set_network '{"offline":true}'
run 06-offline match
ck "$EV/06-offline.json" 'r["offline"] and r["webAttempts"]==0 and r["kind"]=="error"' "with the network cut no web attempt is made"
ck "$EV/06-offline-stub.json" 'r["requests"]==0' "the stand-in saw no request while offline"
c 06-back set_network '{"offline":false}'
# 6. No key: straight to the packs.
c 07-nokey knowledge_run '{"key":""}'
run 07-nokey-run match
ck "$EV/07-nokey-run.json" 'not r["keySet"] and r["webAttempts"]==0 and r["kind"]=="error"' "with no key the web is not asked"
ck "$EV/07-nokey-run-stub.json" 'r["requests"]==0' "the stand-in saw no request without a key"

# 7. The real Brave: the key is read here and sent to the phone; it is never printed.
KEYJSON=$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1] or "{}"); print(json.dumps({"key":d["key"],"web":""}) if d.get("key") else "")' "$(realkey)")
if [ -z "$KEYJSON" ]; then echo "FAIL no BRAVE key in ~/.config/tdsk"; fail=1; else
  c 08-live-key knowledge_run "$KEYJSON"; rm -f "$ROOT"/build/harness-tmp/*.json
  ck "$EV/08-live-key.json" 'r["keySet"] and not r["endpointOverridden"]' "the real key is set and the address is Brave's"
  c 08-live knowledge_run '{"query":"How tall is Mount Everest?"}' 60
  ck "$EV/08-live.json" 'r["kind"]=="ok" and r["text"].startswith("{\"source\": \"web\", \"results\": [{") and any(x in r["text"].split("\"title\"")[1] for x in ("8,84","8,85","8848","8849","29,03","29,03")) and r["webAttempts"]==1' "a live question returns web with the answer in the first result"
  c 08-none knowledge_run '{"query":"What is the population of the town of Zorblax Quimbleton on Mars?"}' 60
  ck "$EV/08-none.json" 'r["kind"]=="ok" and r["text"]=="{\"source\": \"web\", \"results\": []}"' "a question about something that does not exist returns an empty web list"
fi

restore; trap - EXIT
[ $fail = 0 ] && echo "K01 on-device validation: all steps passed" || { echo "K01 on-device validation: FAILED"; exit 1; }
