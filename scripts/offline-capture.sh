#!/usr/bin/env bash
# X01 OPTIONAL secondary evidence: packet capture on the Mac of the phone's USB interface (rvi0), filtered to the
# hosts the app uses (huggingface.co, cdn-lfs*, hf.co, cas-bridge, the Mac LLM server), tailnet range excluded.
# Never the authoritative proof (that is the in-process kill, `state.network.blockedAttempts == 0`).
# Runs only if passwordless sudo works; otherwise prints SKIP and exits 0.
#   scripts/offline-capture.sh start     begin capturing
#   scripts/offline-capture.sh stop      stop; writes docs/ai/evidence/X01/X01-capture.txt (match count, 0 = pass)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EV="$ROOT/docs/ai/evidence/X01"; mkdir -p "$EV" "$ROOT/build"
PID="$ROOT/build/offline-capture.pid"; PCAP="$ROOT/build/offline-capture.pcap"
DEV="${VOLOCAL_DEVICE:-3D3E58F9-30DF-581B-8251-D89C9A52B24B}"
sudo -n true 2>/dev/null || { echo "SKIP: passwordless sudo not available (secondary evidence only)"; exit 0; }
case "${1:-}" in
  start)
    sudo -n rvictl -s "$DEV" >/dev/null 2>&1 || true
    sudo -n tcpdump -i rvi0 -n -w "$PCAP" >/dev/null 2>&1 &
    echo $! > "$PID"; echo "capturing (pid $(cat "$PID"))" ;;
  stop)
    [ -f "$PID" ] && sudo -n kill "$(cat "$PID")" 2>/dev/null; rm -f "$PID"; sleep 1
    sudo -n rvictl -x "$DEV" >/dev/null 2>&1 || true
    # DNS names the phone looked up (and SNI), minus the tailnet range.
    hosts='huggingface\.co|cdn-lfs|hf\.co|cas-bridge|100\.119\.72\.125'
    n=$(tcpdump -nn -r "$PCAP" 2>/dev/null | grep -Ei "$hosts" | grep -v "100\.\(6[4-9]\|[7-9][0-9]\|1[01][0-9]\|12[0-7]\)\." | wc -l | tr -d ' ')
    { echo "matches=$n"; echo "hosts=$hosts"; } > "$EV/X01-capture.txt"
    cat "$EV/X01-capture.txt"; [ "$n" = 0 ] ;;
  *) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
