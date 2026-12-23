#!/usr/bin/env bash
# covers: Volocal/Models/ModelDownloader.swift Volocal/Models/DownloadTransfer.swift Volocal/Models/ModelFileStore.swift Volocal/Debug/HarnessCommandsDownload.swift Volocal/Models/UnifiedModelManager.swift Volocal/App/VolocalApp.swift
# serial-audio
# (serial-audio only so this never overlaps another iPhone script: it fills the phone's disk and backgrounds the app.)
# D03 on-device (Perf build): real HuggingFace download of Gemma 1B (806 MB) with progress samples, cancel keeping the part at
# ~35%, real ENOSPC (preflight refusal, then skip_preflight reserve stop with the .part kept), resume, app backgrounded
# mid-download (pause + auto-resume), app killed mid-download (relaunch auto-resume), sha256 verification, throughput + CPU.
# Needs the device lock (VOLOCAL_LOCK_OWNER). Evidence -> docs/ai/evidence/D03/.
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"; cd "$ROOT"
D=scripts/device.sh
EV=docs/ai/evidence/D03; mkdir -p "$EV"
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
BUNDLE=com.threadedstack.volocal
KEY="gemma-3-1b-it-Q4_K_M.gguf"
REPO_DIR="hf/ggml-org/gemma-3-1b-it-GGUF"
SIZE=806058240
fail() { echo "FAIL: $*" >&2; exit 1; }
# j <file> <python expr over r (result)>: print JSON of the value
j() { python3 -I - "$1" "$2" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1])); r=doc.get("result")
try: print(json.dumps(eval(sys.argv[2])))
except Exception as e: print("ERR %s: ok=%s error=%s" % (type(e).__name__, doc.get("ok"), doc.get("error")))
PY
}
expect() { local v; v=$(j "$1" "$2"); [ "$v" = "true" ] || fail "$3 ($2 => $v in $1)"; echo "ok: $3"; }
# never leave the phone full, whatever fails
trap '$D cmd fill_disk "{\"remove\":true}" >/dev/null 2>&1 || true' EXIT
c() { local out="$EV/$1"; shift; $D cmd "$@" > "$out" || true; }

# --- deploy the optimised build; the default model must have been migrated to hf/ and the pipeline boot from it
CONFIG=Perf $D deploy > "$EV/D03-deploy.log" 2>&1
c 01-scan-before.json scan_models '{}'
expect "$EV/01-scan-before.json" 'any(f["path"].startswith("hf/bartowski/Qwen_Qwen3.5-2B-GGUF/") and not f["partial"] for f in r["files"]) and not any("/" not in f["path"] for f in r["files"])' "default model lives under hf/<author>/<repo>/, none left flat"

# a download left over from an earlier run auto-resumed at launch: cancel it so this run starts clean
$D cmd cancel_download "{\"id\":\"$KEY\"}" > /dev/null 2>&1 || true
# --- 1. fresh download with progress samples; cancel at ~35% keeping the part
c 02-start.json download_model "{\"id\":\"$KEY\",\"fresh\":true}"
expect "$EV/02-start.json" 'r["state"] in ("queued","preflight","downloading")' "download queued"
$D cmd record_state '{"seconds":25,"intervalMs":500,"keys":["models.downloads[0].progress","models.downloads[0].speedMBps"]}' 40 > "$EV/03-progress.json" &
REC=$!
c 04-cancel.json cancel_download "{\"id\":\"$KEY\",\"atFraction\":0.35,\"keepPartial\":true,\"timeout\":240}" 260
wait $REC || true
expect "$EV/04-cancel.json" 'r["state"]=="cancelled" and 0.35 <= r["cancelledAtProgress"] < 0.6' "cancelled at ~35% progress"
python3 -I - "$EV/03-progress.json" "$EV/D03-progress.csv" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))["result"]; s=d["samples"]
rows=[(x["tMs"],x["values"]["models.downloads[0].progress"],x["values"]["models.downloads[0].speedMBps"]) for x in s]
open(sys.argv[2],"w").write("t_ms,progress,speed_MBps\n"+"\n".join("%d,%s,%s"%r for r in rows)+"\n")
p=[r[1] for r in rows if isinstance(r[1],(int,float))]
assert len(p)>=10 and p==sorted(p) and p[-1]>=0.3 and p[0]<p[-1], p
print("ok: %d progress samples, %.3f -> %.3f, monotonic" % (len(p), p[0], p[-1]))
PY
c 05-scan-part.json scan_models '{}'
expect "$EV/05-scan-part.json" 'any(f["path"]=="'$REPO_DIR'/'$KEY'.part" and f["partial"] and 0.3*'$SIZE' < f["bytes"] < 0.6*'$SIZE' for f in r["files"])' "cancel with keepPartial left the .part"
PART0=$(j "$EV/05-scan-part.json" '[f["bytes"] for f in r["files"] if f["partial"]][0]')

# --- the pipeline boots from the migrated default model (model load overlapped the first download; waited here so it is quiet during the disk fill)
c 06a-ready.json wait_ready '{"timeout":240}' 260
expect "$EV/06a-ready.json" 'r["ready"]' "pipeline ready (default model resolves from hf/ after migration)"

# --- 2. real ENOSPC: leave 130 MB free, (a) preflight refuses, (b) skip_preflight writes until the volume refuses (real ENOSPC, or the 64 MB reserve stop if reached first)
c 06-disk-before.json disk_free '{}'
c 07-fill.json fill_disk '{"leaveMB":130,"ttl":900,"timeout":600}' 620
expect "$EV/07-fill.json" 'r["freeMB"] <= 250' "disk filled to <= 250 MB free"
c 08-preflight.json download_model "{\"id\":\"$KEY\"}"
c 09-preflight-wait.json wait_download "{\"id\":\"$KEY\",\"timeout\":60}" 70
expect "$EV/09-preflight-wait.json" 'r["state"]=="failed:diskFull" and r["errorCode"]=="diskFull"' "preflight refuses with diskFull (no write)"
c 10-skip.json download_model "{\"id\":\"$KEY\",\"skip_preflight\":true}"
c 11-skip-wait.json wait_download "{\"id\":\"$KEY\",\"timeout\":240}" 250
expect "$EV/11-skip-wait.json" 'r["state"]=="failed:diskFull" and "storage" in r["error"]' "real ENOSPC stop surfaces diskFull"
expect "$EV/11-skip-wait.json" 'r["volumeFreeMB"] >= 40' "the app stopped with the volume not left at 0 (free >= 40 MB)"
# free the disk first: at ~0 bytes free the harness itself cannot write its reply files
c 14-unfill.json fill_disk '{"remove":true}'
c 15-disk-restored.json disk_free '{}'
expect "$EV/15-disk-restored.json" 'r["freeMB"] > 1500' "filler removed, disk free again"
c 12-scan-enospc.json scan_models '{}'
expect "$EV/12-scan-enospc.json" 'any(f["partial"] and f["bytes"] > '$PART0' for f in r["files"])' "the .part was kept and grew before the stop"

# --- 3. resume; background the app mid-download (pause + auto-resume); kill it (relaunch auto-resume)
c 16-resume.json download_model "{\"id\":\"$KEY\"}"
c 17-p50.json await_progress "{\"id\":\"$KEY\",\"fraction\":0.5,\"timeout\":240}" 250
expect "$EV/17-p50.json" 'r["state"]=="downloading" and r["resumedFromBytes"]>0' "download resumed from the kept .part (resumedFromBytes>0)"
c 18-lock-status.json lock_status '{}'
expect "$EV/18-lock-status.json" 'r["isIdleTimerDisabled"] and "download" in r["awakeHolders"]' "idle timer disabled while downloading"
xcrun devicectl device process launch --device "$DEV" --quiet com.apple.Preferences >/dev/null 2>&1 || fail "could not background the app"
sleep 5
xcrun devicectl device process launch --device "$DEV" --quiet "$BUNDLE" >/dev/null 2>&1 || fail "could not foreground the app"
c 19-after-bg.json await_progress "{\"id\":\"$KEY\",\"fraction\":0.7,\"timeout\":240}" 250
expect "$EV/19-after-bg.json" 'r["state"]=="downloading" and r["progress"]>=0.7' "download continued after returning to the foreground"
$D terminate > /dev/null
$D launch > /dev/null
c 20-after-kill.json wait_download "{\"id\":\"$KEY\",\"timeout\":240}" 250
expect "$EV/20-after-kill.json" 'r["state"]=="done" and r["resumedFromBytes"]>0.5*'$SIZE'' "after kill + relaunch the download auto-resumed and finished"

# --- 4. the file: exact HF size, verified; throughput on the Perf build
c 21-scan-final.json scan_models '{}'
expect "$EV/21-scan-final.json" 'any(f["path"]=="'$REPO_DIR'/'$KEY'" and f["bytes"]=='$SIZE' and not f["partial"] for f in r["files"]) and not any(f["partial"] for f in r["files"])' "final file size equals the HF size, no .part left"
xcrun devicectl device info files --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" --subdirectory "Documents/models/$REPO_DIR" > "$EV/D03-device-files.txt" 2>&1 || true
grep -q "$KEY" "$EV/D03-device-files.txt" || fail "devicectl listing lacks $KEY"
$D state > "$EV/22-state.json"
python3 -I - "$EV/20-after-kill.json" "$EV/22-state.json" "$EV/D03-throughput.json" <<'PY' || fail "throughput record"
import json,sys
r=json.load(open(sys.argv[1]))["result"]; st=json.load(open(sys.argv[2]))
cfg=st["result"]["launch"]["config"] if "result" in st else st["launch"]["config"]
out={"config":cfg,"mbps":r["avgMBps"],"processCpuPercent":r["cpuPercent"],"bytesTransferredThisRun":r["bytes"]-r["resumedFromBytes"],
     "elapsedMs":r["elapsedMs"],"note":"final segment after kill+relaunch; cpu is whole-process getrusage / wall"}
assert cfg=="Perf", cfg
open(sys.argv[3],"w").write(json.dumps(out,indent=1)+"\n"); print("ok:",out)
PY

# --- logs survive terminate/relaunch: pull the file log sink
$D logpull d03-logs > /dev/null
grep -rh '\[dl\]' build/evidence/d03-logs | grep -vE '\] \[dl\]' | sort -n > "$EV/D03-log.txt"
# (the file log sink drops lines while the disk is full, so the preflight refusal itself is proven by 09-preflight-wait.json)
for pat in 'write failed: .* -> diskFull|reserve stop' 'transfer failed .* error=diskFull' 'cancel id=.* keepPartial=true' 'pause id=.* reason=inactive' 'app active: auto-resume' \
           'relaunch resume id=' 'resume from=[1-9][0-9]* etag=ok' 'verify gguf=ok size=ok' 'done ms=[0-9]+'; do
  grep -Eq "$pat" "$EV/D03-log.txt" || fail "log lacks: $pat"
done
echo "ok: all [dl] log lines present"
echo "D03 VALIDATION PASSED"
