#!/usr/bin/env bash
# S05 on-device validation (Voice tab): voice select/speed through the real settings path, unknown voice rejected with no
# download, download on demand, boot fallback to the default cached voice when the persisted voice is missing (one cold
# relaunch), and the end-of-turn pause applied live (a 0.6 s pause splits a sentence at 300 ms but not at 900 ms).
# covers: Volocal/Settings Volocal/TTS Volocal/STT Volocal/App/SettingsStore.swift Volocal/Debug/HarnessCommandsCore.swift
# serial-audio
# Needs the device lock (VOLOCAL_LOCK_OWNER). Utterances are rendered to a file with `say -o` (nothing plays on the Mac).
# Evidence -> docs/ai/evidence/S05/.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/S05"; mkdir -p "$EV"; rm -f "$EV"/*.json "$EV"/*.txt "$EV"/*.log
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
shot() { $D shot "$1" >/dev/null && cp "build/evidence/$1.png" "$EV/$1.png"; }
applog() { $D logs "s05-$1" >/dev/null 2>&1; cp "build/evidence/s05-$1.log" "$EV/log-$1.txt" 2>/dev/null; }
waitstate() { # name 'python expr over r["voice"]' seconds
  for _ in $(seq 1 "$3"); do st "$1"; python3 -I - "$EV/$1.json" "$2" <<'PY' && return 0
import json,sys
d=json.load(open(sys.argv[1])); r=d.get("result",d)
sys.exit(0 if eval(sys.argv[2]) else 1)
PY
  sleep 1; done; return 1
}

$D deploy > "$EV/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-reset reset_chat '{}'

# 1. Voice + speed through the real path. A voice not on disk is downloaded on demand.
c 01-marius set_voice '{"voice":"marius","speed":1.2,"download":true}' 120
ck "$EV/01-marius.json" 'r["voice"]=="marius" and abs(r["speed"]-1.2)<1e-6 and "marius" in r["onDisk"]' "set_voice marius 1.2x"
c 01-fantine set_voice '{"voice":"fantine","download":true}' 120
ck "$EV/01-fantine.json" 'r["voice"]=="fantine"' "set_voice fantine"
c 01-speak speak_test '{"text":"Hello, this is a short voice check."}' 90
ck "$EV/01-speak.json" 'r["error"]=="" and r["spokeMs"]>500 and r["chunks"]>0' "speak_test plays audio in the new voice"

# 2. Unknown voice: an error, no download, nothing changes.
st 02-before
c 02-george set_voice '{"voice":"george","download":true}'
ck "$EV/02-george.json" '"error" in r or r.get("ok") is False' "set_voice george returns an error"
st 02-after
python3 -I - "$EV/02-before.json" "$EV/02-after.json" <<'PY' && echo "PASS george: selected voice and files on disk unchanged" || { echo "FAIL george changed state"; fail=1; }
import json,sys
a,b=[(lambda d:d.get("result",d)["voice"])(json.load(open(p))) for p in sys.argv[1:]]
sys.exit(0 if a["onDisk"]==b["onDisk"] and a["selected"]==b["selected"] else 1)
PY

# 3. Download on demand: remove a voice file, selecting it without download is refused, with download it arrives.
c 03-delete delete_voice '{"voice":"jean"}'
c 03-refused set_voice '{"voice":"jean"}'
ck "$EV/03-refused.json" '"error" in r or r.get("ok") is False' "a voice that is not on disk is refused without download"
st 03-state-refused
ck "$EV/03-state-refused.json" '"jean" not in r["voice"]["onDisk"]' "no download happened for the refused select"
c 03-download set_voice '{"voice":"jean","download":true}' 120
ck "$EV/03-download.json" 'r["voice"]=="jean" and "jean" in r["onDisk"]' "download on demand brings the voice and selects it"

# 4. Settings UI: the Voice tab, controls, sliders drive the same settings.
c 04-open open_settings '{"tab":"voice"}'; sleep 1
c 04-tree ui_tree '{}'
ck "$EV/04-tree.json" 'all(any(e["id"]==i for e in r) for i in ["voice.speed","voice.eou","voice.select.marius","voice.preview.marius"])' "ui_tree lists the voice picker and sliders"
shot S05-voice
c 04-select ui_action '{"id":"voice.select.marius"}'
waitstate 04-state-select 'r["voice"]["selected"]=="marius" and r["voice"]["persisted"]=="marius"' 30 && echo "PASS voice.select.marius selects and persists" || { echo "FAIL voice.select.marius"; fail=1; }
c 04-speed ui_set_text '{"id":"voice.speed","text":"1.35"}'
c 04-eou ui_set_text '{"id":"voice.eou","text":"900"}'
st 04-state-sliders
ck "$EV/04-state-sliders.json" 'abs(r["voice"]["speed"]-1.35)<1e-6 and r["voice"]["eouDebounceMs"]==900 and r["voice"]["settingsEouDebounceMs"]==900' "speed slider 1.35x and pause slider 900 ms apply live"
c 04-eou-bad ui_set_text '{"id":"voice.eou","text":"5000"}'
st 04-state-clamp
ck "$EV/04-state-clamp.json" 'r["voice"]["settingsEouDebounceMs"]==900' "an out-of-range pause (5000) is refused"
shot S05-voice-sliders
c 04-close close_settings '{}'

# 5. End-of-turn pause is live: a 0.6 s pause splits one sentence at 300 ms, not at 900 ms.
A=build/utterances/s05-pause.aiff; mkdir -p build/utterances
say -o build/utterances/s05-a.aiff --data-format=BEI16@16000 "I think that, um, maybe"
say -o build/utterances/s05-b.aiff --data-format=BEI16@16000 "we should go"
ffmpeg -y -loglevel error -i build/utterances/s05-a.aiff -f lavfi -i "anullsrc=r=16000:cl=mono" -i build/utterances/s05-b.aiff \
  -filter_complex "[1:a]atrim=0:0.6[g];[0:a][g][2:a]concat=n=3:v=0:a=1,adelay=300|300,apad=pad_dur=0.3" -ar 16000 -ac 1 -c:a pcm_s16be -f aiff "$A" || { echo "FAIL ffmpeg"; exit 1; }
xcrun devicectl device copy to --device "${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}" --domain-type appDataContainer \
  --domain-identifier com.threadedstack.volocal --source "$A" --destination Documents/s05-pause.aiff --quiet >/dev/null 2>&1 || { echo "FAIL push utterance"; exit 1; }
eou_run() { # ms tag
  c "05-set-$2" set_eou "{\"ms\":$1}"
  c "05-reset-$2" reset_chat '{}'; st "05-before-$2"
  c "05-inject-$2" inject_audio '{"path":"s05-pause.aiff"}' 90
  # Recognition can trail the audio; read the count once it has stopped moving (no fixed sleep).
  local last=-1 n=0 i=0
  while [ $i -lt 30 ]; do st "05-after-$2"; n=$(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d.get("result",d)["voice"]["eouCount"])' "$EV/05-after-$2.json")
    [ "$n" = "$last" ] && [ $i -ge 3 ] && break; last=$n; i=$((i+1)); sleep 0.5; done
  c "05-done-$2" reset_chat '{}'
  python3 -I - "$EV/05-before-$2.json" "$EV/05-after-$2.json" "$1" <<'PY'
import json,sys
def v(p): d=json.load(open(p)); return d.get("result",d)["voice"]
b,a,ms=v(sys.argv[1]),v(sys.argv[2]),int(sys.argv[3])
n=a["eouCount"]-b["eouCount"]
print(n, a["eouDebounceMs"])
PY
}
r300=$(eou_run 300 e300); r900=$(eou_run 900 e900)
echo "eou 300ms -> utterances/debounce: $r300 ; eou 900ms -> $r900" | tee "$EV/05-summary.txt"
[ "${r300%% *}" = "2" ] && [ "${r300##* }" = "300" ] && echo "PASS 300 ms: the 0.6 s pause splits into two utterances" || { echo "FAIL 300 ms split ($r300)"; fail=1; }
[ "${r900%% *}" = "1" ] && [ "${r900##* }" = "900" ] && echo "PASS 900 ms: one utterance" || { echo "FAIL 900 ms ($r900)"; fail=1; }

# 6. Boot fallback (the only cold relaunch): the persisted voice's file is gone -> the default cached voice is used.
c 06-set set_voice '{"voice":"marius","download":true}' 60
c 06-delete delete_voice '{"voice":"marius"}'
$D terminate >/dev/null 2>&1; $D launch >/dev/null 2>&1
c 06-ready wait_ready '{"timeout":240}' 260
st 06-state
ck "$EV/06-state.json" 'r["voice"]["persisted"]=="marius" and r["voice"]["selected"]=="alba" and "marius" not in r["voice"]["onDisk"]' "boot with a missing persisted voice falls back to alba (setting kept)"
applog boot
grep -q "voice fallback persisted=marius using=alba" "$EV/log-boot.txt" && echo "PASS log [tts] voice fallback" || { echo "FAIL fallback log"; fail=1; }
# Restore the user's defaults.
c 07-restore set_voice '{"voice":"alba","speed":1.0}' 60
c 07-eou set_eou '{"ms":300}'
st 07-final
applog final
exit $fail
