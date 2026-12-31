#!/usr/bin/env bash
# X01 on-device validation: offline-first boot. Cold boots with the in-process network kill (-VolocalOffline 1) must
# reach ready and hold a full conversation (text turn + STT audio turn) with blockedAttempts == 0, also right after a
# disk-fill + Caches purge; a missing speech-model component gives a clear offline notice and no network attempt.
# covers: Volocal/App/NetworkGate.swift Volocal/App/VolocalApp.swift Volocal/App/DrawerOverlay.swift
# covers: Volocal/Models/UnifiedModelManager.swift Volocal/Models/ModelRegistry.swift Volocal/Models/OnboardingView.swift
# covers: Volocal/STT/STTManager.swift Volocal/TTS/TTSManager.swift Volocal/Debug/HarnessCommandsCore.swift
# covers: Volocal/Debug/OfflineGuard.swift scripts/offline-capture.sh
# serial-audio
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/X01"; mkdir -p "$EV" "$ROOT/build/evidence"
D=scripts/device.sh
fail=0
ck() { python3 -I - "$1" "$2" "$3" <<'PY' || fail=1
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
ok=bool(eval(sys.argv[2]))
print(("PASS " if ok else "FAIL ")+sys.argv[3]); sys.exit(0 if ok else 1)
PY
}
c() { local n="$1"; shift; $D cmd "$@" > "$EV/$n.json" 2>&1; }
st() { $D state > "$EV/$1.json" 2>&1; }
# Fresh process with the kill from its first line, then wait for ready (or, with $2=noready, just for the harness).
boot_offline() { $D terminate >/dev/null; $D launch -VolocalOffline 1 >/dev/null || return 1; sleep 3; c "$1-ready" wait_ready '{"timeout":240}' 260; }
cleanup() { $D cmd fill_disk '{"remove":true}' >/dev/null 2>&1; $D cmd hide_models '{"component":"tts","hidden":false}' >/dev/null 2>&1
            $D cmd hide_models '{"component":"stt","hidden":false}' >/dev/null 2>&1; }
trap cleanup EXIT

AIFF=$(scripts/make-utterance.sh "Tell me a short joke" --gap-ms 400) || { echo "FAIL make-utterance"; exit 1; }
$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-online wait_ready '{"timeout":300}' 320
$D cmd set_setting '{"key":"debug.moodPrefill","value":true}' > /dev/null   # the production setting: p01 leaves it off in the persisted settings
$D push "$AIFF" Documents/x01-joke.aiff >/dev/null

# 1. Cold boot offline, then a full conversation. Nothing may even try the network.
boot_offline 01 || { echo "FAIL offline boot"; exit 1; }
st 01-boot
ck "$EV/01-boot.json" "r['network']['offline'] and r['network']['blockedAttempts']==0 and r['network']['blockedHosts']=={}" "offline cold boot reached ready with blockedAttempts=0"
c 01-erase timeline_erase '{}'   # a clean saved conversation: the rows read below are this turn's
c 02-turn-text inject_transcript '{"text":"What is the capital of France?"}' && c 02-wait wait_turn '{"timeout":90}' 100
# With knowledge_search on offer, the default model (Volocal v5) looks a fact question up first; offline with no pack installed that returns nothing and the
# model says so (docs/ai/knowledge-search-plan.md section 3). The offline criterion: the turn finishes with a spoken, non-error
# reply and nothing touched the network (checked by blockedAttempts below and in 03-state).
c 02-rows timeline_rows '{"last":6}'
st 02-state
ck "$EV/02-wait.json" "isinstance(r,str) and len(r.strip())>0" "text turn answered offline: wait_turn returned a non-empty reply (it returns \"\" when the turn ended without one) and did not time out"
ck "$EV/02-rows.json" "[x['role'] for x in r['rows'] if x['role']!='tool'][-2:]==['user','assistant'] and 'capital of France' in [x for x in r['rows'] if x['role']=='user'][-1]['text'] and len([x for x in r['rows'] if x['role']=='assistant'][-1]['text'].strip())>0 and ('paris' in [x for x in r['rows'] if x['role']=='assistant'][-1]['text'].lower() or any(x['role']=='tool' and x.get('tool')=='knowledge_search' for x in r['rows'][[i for i,x in enumerate(r['rows']) if x['role']=='user'][-1]:]))" "the offline text turn is saved as a user row and an assistant reply that either names Paris or follows a knowledge_search tool row"
ck "$EV/02-state.json" "r['network']['blockedAttempts']==0 and r['network']['blockedHosts']=={} and not r['tts'].get('error')" "the offline text turn made no network attempt and speech did not fail"
c 03-turn-audio inject_audio '{"path":"x01-joke.aiff"}' 90 && c 03-wait wait_turn '{"timeout":90}' 100
st 03-state
ck "$EV/03-state.json" "r['network']['blockedAttempts']==0 and r['network']['blockedHosts']=={} and not r['tts'].get('error') and not r['stt'].get('error')" "STT audio turn + speech offline, blockedAttempts=0"
$D shot X01-speaking >/dev/null 2>&1 && cp build/evidence/X01-speaking.png "$EV/" 2>/dev/null

# 2. The same after a disk-fill and an OS-style Caches purge.
c 04-fill fill_disk '{"leaveMB":300,"ttl":300}' 120
c 04-wipe wipe_caches
ck "$EV/04-wipe.json" "r['sttComplete'] and r['ttsComplete']" "speech models survive a Caches wipe (persistent dirs)"
boot_offline 05 || { echo "FAIL offline boot after wipe"; exit 1; }
st 05-boot
ck "$EV/05-boot.json" "r['network']['blockedAttempts']==0 and r['models']['allReady']" "offline boot after disk-fill + Caches wipe: ready, blockedAttempts=0"
c 05-unfill fill_disk '{"remove":true}'

# 3. A missing component: clear offline notice, no network attempt, no ready pipeline.
c 06-hide hide_models '{"component":"tts","hidden":true}'
$D terminate >/dev/null; $D launch -VolocalOffline 1 >/dev/null; sleep 8
st 06-missing
ck "$EV/06-missing.json" "not r['models']['allReady'] and 'offline' in r['models']['missingNotice'] and len(r['models']['ttsMissing'])>0 and r['network']['blockedAttempts']==0" "missing TTS: clear offline notice, blockedAttempts=0"
$D shot X01-missing >/dev/null 2>&1 && cp build/evidence/X01-missing.png "$EV/" 2>/dev/null
c 06-restore hide_models '{"component":"tts","hidden":false}'

# 4. The file log of the offline boots: boot line present, no download / HF / remote / model-probe line.
$D logpull x01-logs >/dev/null 2>&1; LOGS="$ROOT/build/evidence/x01-logs"
# Only the launches the app marked offline (<launchID>.offline, written at launch by -VolocalOffline 1): this script made the
# newest three (01 boot, 05 boot, 06 missing-component boot). Online launches' logs are left untouched on the phone.
: > "$EV/boot-logs.txt"
for m in $(ls "$LOGS"/*.offline 2>/dev/null | sort | tail -3); do cat "${m%.offline}.log" >> "$EV/boot-logs.txt" 2>/dev/null; done
grep -E "\[boot\] offline ready_ms=" "$EV/boot-logs.txt" | tail -3 | tee "$EV/boot-lines.txt"
if [ -s "$EV/boot-lines.txt" ]; then echo "PASS [boot] offline ready_ms logged"; else echo "FAIL no [boot] offline line"; fail=1; fi
if grep -E "\[dl\]|\[hf\]|\[remote|Downloading Parakeet|Downloading PocketTTS" "$EV/boot-logs.txt" | grep -v "gate" > "$EV/offending.txt" && [ -s "$EV/offending.txt" ]; then
  echo "FAIL network-ish log lines in the offline boots:"; head -5 "$EV/offending.txt"; fail=1
else echo "PASS no [dl]/[hf]/[remote]/model-probe lines in the boot logs"; fi

[ $fail = 0 ] && echo "X01 PASS" || { echo "X01 FAIL"; exit 1; }
