#!/usr/bin/env python3
"""Reads English Wikipedia's Vital Articles lists and writes the article list of each knowledge pack.

  vital-lists.py <out dir>

Writes <out dir>/lists.json: {"date", "pages": {page: revision id}, "packs": [{"id", "title", "level", "articles": [...]}]}.
General is level 3 (999 articles). The 11 topic packs are the 11 sections of level 4; an article that is in level 3 or in an
earlier pack is left out of a topic pack, so nothing is stored twice. Page text is saved in <out dir>/raw/.
"""
import sys
sys.dont_write_bytecode = True
import datetime, json, pathlib, re, time, urllib.parse, urllib.request

UA = "volocal-knowledge/1.0 (https://github.com/threadedstack/volocal; pack builder)"
API = "https://en.wikipedia.org/w/api.php"

# (pack id, pack title, list page)
PACKS = [
    ("general", "General", "Wikipedia:Vital articles/Level 3"),
    ("people", "People", "Wikipedia:Vital articles/Level 4/People"),
    ("history", "History", "Wikipedia:Vital articles/Level 4/History"),
    ("geography", "Geography", "Wikipedia:Vital articles/Level 4/Geography"),
    ("arts", "Arts", "Wikipedia:Vital articles/Level 4/Arts"),
    ("everyday-life", "Everyday life", "Wikipedia:Vital articles/Level 4/Everyday life"),
    ("philosophy-and-religion", "Philosophy and religion", "Wikipedia:Vital articles/Level 4/Philosophy and religion"),
    ("society-and-social-sciences", "Society and social sciences", "Wikipedia:Vital articles/Level 4/Society and social sciences"),
    ("biology-and-health-sciences", "Biology and health sciences", "Wikipedia:Vital articles/Level 4/Biology and health sciences"),
    ("physical-sciences", "Physical sciences", "Wikipedia:Vital articles/Level 4/Physical sciences"),
    ("mathematics", "Mathematics", "Wikipedia:Vital articles/Level 4/Mathematics"),
    ("technology", "Technology", "Wikipedia:Vital articles/Level 4/Technology"),
]

ICON = re.compile(r"\{\{\s*Icon\s*\|[^}]*\}\}", re.I)
LINK = re.compile(r"\[\[([^\[\]|]+)(?:\|[^\[\]]*)?\]\]")
ITEM = re.compile(r"^\s*[#*]+")

def fetch_wikitext(page):
    q = urllib.parse.urlencode({"action": "query", "prop": "revisions", "rvprop": "ids|content", "rvslots": "main",
                                "titles": page, "format": "json", "formatversion": "2"})
    req = urllib.request.Request(API + "?" + q, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=60) as r:
        rev = json.load(r)["query"]["pages"][0]["revisions"][0]
    return rev["revid"], rev["slots"]["main"]["content"]

def parse_titles(wikitext):
    """The article named by each list item: the first link after the icons. Level markers and notes link elsewhere."""
    titles = []
    for line in wikitext.splitlines():
        if not ITEM.match(line):
            continue
        line = ICON.sub("", ITEM.sub("", line, count=1))
        m = LINK.search(line)
        if not m:
            continue
        t = m.group(1).split("#")[0].strip().replace("_", " ")
        if not t or t.startswith(":") or re.match(r"(?i)(wikipedia|file|category|template|help|portal|talk):", t):
            continue
        titles.append(t)
    return titles

def main(out):
    out = pathlib.Path(out)
    (out / "raw").mkdir(parents=True, exist_ok=True)
    pages, packs, seen = {}, [], set()
    for pid, title, page in PACKS:
        rev, text = fetch_wikitext(page)
        (out / "raw" / (pid + ".wikitext")).write_text(text)
        pages[page] = rev
        arts = []
        for t in parse_titles(text):
            key = t[0].upper() + t[1:]
            if key in seen:
                continue
            seen.add(key)
            arts.append(key)
        packs.append({"id": pid, "title": title, "level": 3 if pid == "general" else 4, "articles": arts})
        print(f"{pid}: {len(arts)} articles (revision {rev})")
        time.sleep(1)
    (out / "lists.json").write_text(json.dumps({"date": datetime.date.today().isoformat(), "pages": pages, "packs": packs}, indent=1))

if __name__ == "__main__":
    main(sys.argv[1])
