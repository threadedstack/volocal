#!/usr/bin/env python3
"""Stand-in for Brave's LLM Context endpoint, for validation/k01.sh: the answers Brave cannot be made to give on demand
(a used-up quota, a server error, a slow reply, an answer with no match).

  brave-stub.py [--port 8787]

  GET /res/v1/llm/context?...   answers according to the current mode
  GET /_mode/<name>             sets the mode: match | empty | unrelated | s401 | s429 | s500 | garbage | slow
  GET /_count                   {"requests": n, "lastQuery": "...", "tokenSeen": bool, "params": {...}}  (the key is never stored)
  GET /_reset                   zeroes the counters
"""
import json, sys, threading, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SLOW_SECONDS = 6
MATCH = {"grounding": {"generic": [
    {"url": "https://example.test/everest", "title": "Mount Everest",
     "snippets": ["Mount Everest is Earth's highest mountain above sea level, located in the Himalayas on the border between Nepal and China. "
                  "Its elevation of 8,848.86 metres was most recently established in 2020 by the Nepali and Chinese authorities."]},
    {"url": "https://example.test/ships", "title": "Tall ships",
     "snippets": ["The tall ships regatta draws large crowds to the harbour every summer, with dozens of vessels from many countries taking part "
                  "in the parade of sail along the coast and the festivities ashore."]}]}}
UNRELATED = {"grounding": {"generic": [
    {"url": "https://example.test/ships", "title": "Tall ships",
     "snippets": ["The tall ships regatta draws large crowds to the harbour every summer, with dozens of vessels from many countries taking part "
                  "in the parade of sail along the coast and the festivities ashore."]}]}}
EMPTY = {"grounding": {"generic": []}}

state = {"mode": "match", "requests": 0, "lastQuery": None, "tokenSeen": False, "params": {}}
lock = threading.Lock()

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(data))); self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        if u.path.startswith("/_mode/"):
            with lock: state["mode"] = u.path.split("/", 2)[2]
            return self.send(200, {"mode": state["mode"]})
        if u.path == "/_count":
            with lock: return self.send(200, {k: v for k, v in state.items() if k != "mode"} | {"mode": state["mode"]})
        if u.path == "/_reset":
            with lock: state.update(requests=0, lastQuery=None, tokenSeen=False, params={})
            return self.send(200, {})
        if u.path != "/res/v1/llm/context": return self.send(404, {})
        q = urllib.parse.parse_qs(u.query)
        with lock:
            state["requests"] += 1; state["lastQuery"] = (q.get("q") or [""])[0]
            state["tokenSeen"] = bool(self.headers.get("X-Subscription-Token"))
            state["params"] = {k: v[0] for k, v in q.items() if k != "q"}
            mode = state["mode"]
        if mode == "slow": time.sleep(SLOW_SECONDS); mode = "match"
        if mode == "match": return self.send(200, MATCH)
        if mode == "unrelated": return self.send(200, UNRELATED)
        if mode == "empty": return self.send(200, EMPTY)
        if mode in ("s401", "s429", "s500"): return self.send(int(mode[1:]), {"error": mode})
        if mode == "garbage": return self.send(200, b"<html>not json</html>", "text/html")
        return self.send(400, {"error": "unknown mode"})

if __name__ == "__main__":
    port = int(sys.argv[sys.argv.index("--port") + 1]) if "--port" in sys.argv else 8787
    ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()
