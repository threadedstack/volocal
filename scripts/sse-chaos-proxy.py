#!/usr/bin/env python3
"""Fault-injecting proxy between the phone and llama-server (R04, plan R3-5).

  scripts/sse-chaos-proxy.py --listen-host 100.119.72.125 --listen-port 8081 \
      --upstream http://100.119.72.125:8080 [fault]

Exactly one fault per run (none = transparent pass-through):
  --status N                 answer every request with HTTP N (401, 500, ...) and a JSON error body
  --first-byte-delay-ms N    wait N ms before forwarding a chat request (first-token timeout)
  --cut-after-bytes K        forward K bytes of the chat response body, then end the stream cleanly
                             (terminating chunk sent, no `data: [DONE]`) -> "truncated"
                             add --cut-abrupt to drop the socket without the terminating chunk
  --stall-after-bytes K      forward K bytes, then go silent but keep the socket open (mid-stream stall)
  --cut-after-chars N        like --cut-after-bytes but counted in delta.content characters; cuts on an SSE event
                             boundary (after the event that reaches N). Use N>=80 to be sure a whole sentence went out
  --stall-after-chars N      same trigger, then stall (recommended for case (d): N=80 puts the stall after the first sentence)
  --cut-after-events N / --stall-after-events N   same, counted in complete SSE events
  --reasoning-only           rewrite every delta.content as delta.reasoning_content (model "thinks" forever)
Faults other than --status apply only to POST .../chat/completions; models listing passes through.
Stdlib only. Every request and injected fault is logged to stderr with a monotonic ms timestamp.
"""
import argparse
import http.client
import json
import socket
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T0 = time.monotonic()
ARGS = None


def log(msg):
    print(f"[chaos +{int((time.monotonic() - T0) * 1000)}ms] {msg}", file=sys.stderr, flush=True)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):  # silence default access log
        pass

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def _send_chunk(self, data):
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def _is_chat(self):
        return self.command == "POST" and self.path.split("?")[0].endswith("/chat/completions")

    def _handle(self):
        body = self._body()
        log(f"{self.command} {self.path} bytes={len(body)}")
        if ARGS.status:
            payload = json.dumps({"error": {"message": f"chaos status {ARGS.status}", "code": ARGS.status}}).encode()
            self.send_response(ARGS.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            log(f"fault status={ARGS.status}")
            return
        chat = self._is_chat()
        if chat and ARGS.first_byte_delay_ms:
            log(f"fault first-byte-delay {ARGS.first_byte_delay_ms}ms")
            time.sleep(ARGS.first_byte_delay_ms / 1000.0)
        up = urllib.parse.urlparse(ARGS.upstream)
        conn = http.client.HTTPConnection(up.hostname, up.port or 80, timeout=300)
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "connection", "content-length", "accept-encoding")}
        try:
            conn.request(self.command, self.path, body=body or None, headers=hdrs)
            resp = conn.getresponse()
        except Exception as e:
            log(f"upstream error {e!r}")
            self.send_error(502, "upstream unreachable")
            return
        ctype = resp.getheader("Content-Type", "")
        streaming = chat and "text/event-stream" in ctype
        if chat and not streaming and (ARGS.cut_after_bytes is not None or ARGS.stall_after_bytes is not None
                or ARGS.cut_after_chars or ARGS.stall_after_chars or ARGS.cut_after_events or ARGS.stall_after_events
                or ARGS.reasoning_only):
            log(f"fault not applicable (response is not a stream: status={resp.status} type={ctype})")
        if not streaming:
            data = resp.read()
            self.send_response(resp.status)
            self.send_header("Content-Type", ctype or "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            conn.close()
            return
        self.send_response(resp.status)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.flush()
        sent = 0
        chars = 0
        events = 0
        try:
            while True:
                line = resp.readline()
                if not line:
                    break
                if ARGS.reasoning_only:
                    line = self._to_reasoning(line)
                if self._boundary_hit(line, chars, events, "cut"):
                    log(f"fault cut at event boundary chars={chars} events={events} abrupt={ARGS.cut_abrupt}")
                    if not ARGS.cut_abrupt:
                        self.wfile.write(b"0\r\n\r\n")
                        self.wfile.flush()
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    return
                if self._boundary_hit(line, chars, events, "stall"):
                    log(f"fault stall at event boundary chars={chars} events={events} (holding socket open)")
                    self._hold_open()
                    return
                if ARGS.cut_after_bytes is not None and sent + len(line) > ARGS.cut_after_bytes:
                    keep = ARGS.cut_after_bytes - sent
                    if keep > 0:
                        self._send_chunk(line[:keep])
                        sent += keep
                    log(f"fault cut after {sent} bytes abrupt={ARGS.cut_abrupt}")
                    if not ARGS.cut_abrupt:
                        self.wfile.write(b"0\r\n\r\n")
                        self.wfile.flush()
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    return
                if ARGS.stall_after_bytes is not None and sent + len(line) > ARGS.stall_after_bytes:
                    keep = ARGS.stall_after_bytes - sent
                    if keep > 0:
                        self._send_chunk(line[:keep])
                        sent += keep
                    log(f"fault stall after {sent} bytes (holding socket open)")
                    self._hold_open()
                    self.close_connection = True
                    return
                self._send_chunk(line)
                sent += len(line)
                if line.startswith(b"data: ") and line.strip() != b"data: [DONE]":
                    try:
                        for ch in json.loads(line[6:]).get("choices", []):
                            chars += len((ch.get("delta") or {}).get("content") or "")
                    except ValueError:
                        pass
                if line.strip() == b"":
                    events += 1
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
            log(f"stream complete bytes={sent}")
        except (BrokenPipeError, ConnectionResetError):
            log("client disconnected")
            self.close_connection = True
        finally:
            conn.close()

    @staticmethod
    def _boundary_hit(line, chars, events, kind):
        """True when `line` is an event-ending blank line and the char/event threshold for `kind` is reached."""
        if line.strip() != b"":
            return False
        c = ARGS.cut_after_chars if kind == "cut" else ARGS.stall_after_chars
        e = ARGS.cut_after_events if kind == "cut" else ARGS.stall_after_events
        return bool((c and chars >= c) or (e and events >= e))

    def _hold_open(self):
        deadline = time.monotonic() + 120
        self.connection.settimeout(1.0)
        while time.monotonic() < deadline:
            try:
                if self.connection.recv(1, socket.MSG_PEEK) == b"":
                    log("client closed during stall")
                    break
            except socket.timeout:
                continue
            except OSError:
                break
        self.close_connection = True

    @staticmethod
    def _to_reasoning(line):
        if not line.startswith(b"data: ") or line.strip() == b"data: [DONE]":
            return line
        try:
            obj = json.loads(line[6:])
            for ch in obj.get("choices", []):
                d = ch.get("delta") or {}
                if d.get("content"):
                    d["reasoning_content"] = d.pop("content")
            return b"data: " + json.dumps(obj).encode() + b"\n"
        except ValueError:
            return line

    do_GET = do_POST = do_PUT = do_DELETE = do_OPTIONS = _handle


def main():
    global ARGS
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--listen-host", default="100.119.72.125")
    p.add_argument("--listen-port", type=int, default=8081)
    p.add_argument("--upstream", default="http://100.119.72.125:8080")
    p.add_argument("--status", type=int)
    p.add_argument("--first-byte-delay-ms", type=int, default=0)
    p.add_argument("--cut-after-bytes", type=int)
    p.add_argument("--cut-abrupt", action="store_true")
    p.add_argument("--stall-after-bytes", type=int)
    for n in ("cut-after-chars", "stall-after-chars", "cut-after-events", "stall-after-events"):
        p.add_argument("--" + n, type=int, default=0)
    p.add_argument("--reasoning-only", action="store_true")
    ARGS = p.parse_args()
    srv = ThreadingHTTPServer((ARGS.listen_host, ARGS.listen_port), Handler)
    srv.daemon_threads = True
    log(f"listening on {ARGS.listen_host}:{ARGS.listen_port} -> {ARGS.upstream} faults="
        f"{ {k: v for k, v in vars(ARGS).items() if k not in ('listen_host', 'listen_port', 'upstream') and v} }")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
