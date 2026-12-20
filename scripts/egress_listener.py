#!/usr/bin/env python3
"""Mac-side independent egress observer for G1 #3. Logs anything that reaches this Mac: TCP connects (any data),
UDP datagrams, and mDNS multicast packets (joins 224.0.0.251:5353 without root). Usage:
  egress_listener.py <tcpPort> <udpPort> <logfile> <seconds> [tag]
Every event is one line: epoch peer proto bytes-preview. A positive control (guard off) must produce events."""
PHONE = {"192.168.0.10", "100.94.211.17"}   # iPhone LAN / tailnet addresses
import socket, struct, sys, threading, time, select
tcp, udp, log, secs = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], float(sys.argv[4])
tag = sys.argv[5] if len(sys.argv) > 5 else ""
f = open(log, "w", buffering=1); lock = threading.Lock()
def emit(peer, proto, data):
    with lock: f.write(f"{time.time():.3f} {peer} {proto} {data[:120]!r}\n")
ts = socket.socket(); ts.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); ts.bind(("0.0.0.0", tcp)); ts.listen(32)
us = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); us.bind(("0.0.0.0", udp))
ms = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); ms.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try: ms.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
except Exception: pass
ms.bind(("", 5353))
ms.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, struct.pack("4s4s", socket.inet_aton("224.0.0.251"), socket.inet_aton("0.0.0.0")))
emit("local", "READY", b"")
end = time.time() + secs
socks = [ts, us, ms]; conns = []
while time.time() < end:
    r, _, _ = select.select(socks + conns, [], [], 0.2)
    for s in r:
        if s is ts:
            c, a = ts.accept(); emit(f"{a[0]}:{a[1]}", "TCP-CONNECT", b""); conns.append(c)
        elif s is us:
            d, a = us.recvfrom(2048); emit(f"{a[0]}:{a[1]}", "UDP", d)
        elif s is ms:
            d, a = ms.recvfrom(4096)
            # only report packets from other hosts (only the phone's address or the unique tag; other hosts' chatter is not the phone's)
            if (tag and tag.encode() in d) or a[0] in PHONE:
                emit(f"{a[0]}:{a[1]}", "MDNS", d)
        else:
            try: d = s.recv(2048)
            except Exception: d = b""
            if d: emit(s.getpeername()[0], "TCP-DATA", d)
            else: conns.remove(s); s.close()
emit("local", "DONE", b"")
