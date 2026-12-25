# Fetches Brave's LLM Context answer for each question and saves the response as it came, one file per question.
# usage: python3 -I fetch.py <questions.json> <raw-dir> <meta.json>
import json, os, re, sys, time, urllib.parse, urllib.request, urllib.error
qfile, rawdir, metafile = sys.argv[1:4]

def key():
    d = os.path.expanduser("~/.config/tdsk")
    for f in sorted(os.listdir(d)):
        if not f.endswith(".yaml"): continue
        for line in open(os.path.join(d, f), encoding="utf-8"):
            mm = re.match(r"\s+([A-Za-z0-9_]*BRAVE[A-Za-z0-9_]*):\s*['\"]?([^'\"\s#]+)", line)
            if mm: return mm.group(2)
    sys.exit("no BRAVE entry in ~/.config/tdsk")
KEY = key()

Q = json.load(open(qfile)); meta = []
for i, item in enumerate(Q):
    url = "https://api.search.brave.com/res/v1/llm/context?" + urllib.parse.urlencode(
        {"q": item["q"], "context_threshold_mode": "strict", "maximum_number_of_urls": 3})
    req = urllib.request.Request(url, headers={"X-Subscription-Token": KEY, "Accept": "application/json"})
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=15) as r: st, body = r.status, r.read()
    except urllib.error.HTTPError as e: st, body = e.code, e.read()
    ms = round((time.time() - t0) * 1000)
    open(os.path.join(rawdir, f"{i:02d}.json"), "wb").write(body)
    meta.append(dict(i=i, status=st, ms=ms, bytes=len(body)))
    time.sleep(1.1)
json.dump(meta, open(metafile, "w"), indent=1)
print("requests", len(meta), "status 200:", sum(m["status"] == 200 for m in meta), "ms min/median/max",
      min(m["ms"] for m in meta), sorted(m["ms"] for m in meta)[len(meta)//2], max(m["ms"] for m in meta))
