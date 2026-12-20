#!/bin/bash
cd /Users/lancetipton/keg-hub/external/apps/volocal
E=build/evidence
for i in control 1 2 3; do
  if [ $i = control ]; then scripts/device.sh launch >/dev/null 2>&1; N=G1-3-surface-control; else scripts/device.sh launch -VolocalOffline 1 >/dev/null 2>&1; N=G1-3-surface-blocked$i; fi
  sleep 4
  python3 scripts/egress_listener.py 47001 47002 $E/$N-mac.log 80 tg$i 100.94.211.17 47123,47124 & LP=$!
  sleep 2
  scripts/device.sh cmd net_surface_probe "{\"host\":\"100.119.72.125\",\"tag\":\"tg$i\",\"tcpPort\":47001,\"udpPort\":47002,\"cListenPort\":47123,\"swiftListenPort\":47124,\"listenSeconds\":8}" 150 > $E/$N-phone.json
  wait $LP
  echo "run $i: lines=$(grep -c . $E/$N-mac.log) nonIngress=$(grep -v 'INGRESS-TRY\|READY\|DONE' $E/$N-mac.log | wc -l) ingressOK=$(grep -c 'rc=0' $E/$N-mac.log) last=$(tail -1 $E/$N-mac.log)"
done
echo ALLDONE
