#!/usr/bin/env python3
"""Knowledge pack builder (knowledge search plan, section 4).

  build-pack.py build  --model <bge gguf> --cache <dir> --out <dir> (--lists <lists.json> --pack <id> | --id <id> --title <t> --titles "A|B|C")
  build-pack.py verify --model <bge gguf> --fixture <passage-fixture.json> [--catalog packs.json] [--cache <dir>] <pack.vkp>...
  build-pack.py catalog --out <packs.json> <entry.catalog.json>...

`build` fetches each article's plain text and revision id from Wikipedia's API one request at a time (a User-Agent that names the
project, waiting as long as Wikipedia asks on "too many requests"), drops headings and the reference sections, splits the text into
passages, embeds the passages with `llama-embedding` and the settings `scripts/fixtures/recall-calibrate.py` uses (same model file,
CPU, CLS pooling, L2 normalised, no prefix), and writes `<id>.vkp` and `<id>.catalog.json`.

The splitter is `split_passages`; the fixture `VolocalTests/Resources/passage-fixture.json` holds its inputs and expected passages
and is checked by `test-splitter.py` here and by `PassageSplitterTests` on the phone's Swift copy.
"""
import sys
sys.dont_write_bytecode = True
import argparse, datetime, hashlib, json, math, os, pathlib, re, sqlite3, struct, subprocess, tempfile, time, unicodedata
import urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[2]
_EMBEDDER_SRC = (ROOT / "Volocal/Memory/EmbedderModel.swift").read_text()
MODEL_NAME = re.search(r'modelID = "([^"]+)"', _EMBEDDER_SRC).group(1)
MODEL_SHA256 = re.search(r'static let sha256 = "([0-9a-f]{64})"', _EMBEDDER_SRC).group(1)
VECTOR_SIZE = int(re.search(r'static let dims = (\d+)', _EMBEDDER_SRC).group(1))
FORMAT_VERSION = 1
LICENSE = "CC BY-SA 4.0"
LICENSE_URL = "https://creativecommons.org/licenses/by-sa/4.0/"
UA = "volocal-knowledge/1.0 (https://github.com/threadedstack/volocal; pack builder)"
API = "https://en.wikipedia.org/w/api.php"
REPO = "threadedstack/volocal-knowledge"
RELEASE_TAG = "packs-v1"
MIN_WORDS, MAX_WORDS = 20, 55
THREADS = 2   # threads of each llama-embedding process: three at once run faster with 2 each than with all cores each
WORKERS = 3   # passage batches embedded at once while the next article is fetched

# --------------------------------------------------------------------------------------------------------------------
# The splitter. The Swift copy (Volocal/Knowledge/PassageSplitter.swift) follows these rules exactly.
#
#  * Whitespace is a Unicode "Zs", "Zl" or "Zp" character or one of \t \n \r \x0b \x0c U+0085. Characters are Unicode code points
#    (a space followed by a combining mark is two characters). A word is a run of non-whitespace.
#  * The text is cut into lines at \n and \r. A line break always ends a sentence. Empty lines are dropped.
#  * A line is cut into sentences. A sentence ends at a run of ". ! ?", followed by any closing marks (" ' ” ’ ) ]), when
#    whitespace follows and the next character starts a sentence: a letter of category Lu, an ASCII digit, or one of " “ ‘ ' ( [.
#    A single "." does not end a sentence after an abbreviation: a token (ASCII lower-cased, without leading characters that are not
#    ASCII letters or digits) in ABBREVIATIONS, or letters a-z separated by single periods ("j", "u.s", "e.g").
#  * Each sentence has its whitespace runs collapsed to one space and its ends trimmed.
#  * Passages: sentences are added to the current passage; once it holds at least 20 words it is closed. A sentence that would
#    take a passage under 20 words past 55 closes that passage first. A sentence over 55 words is a passage of its own.
#  * A passage that closes under 20 words is joined to the passage before it when the two together are at most 55 words.
# --------------------------------------------------------------------------------------------------------------------
ABBREVIATIONS = {"mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "mt", "vs", "approx", "inc", "ltd", "co"}
TERMINATORS = ".!?"
CLOSERS = "\"'”’)]"
OPENERS = "\"“‘'(["

def is_ws(c):
    return c in "\t\n\r\x0b\x0c\x85" or unicodedata.category(c) in ("Zs", "Zl", "Zp")

def words(text):
    out, cur = [], []
    for c in text:
        if is_ws(c):
            if cur: out.append("".join(cur)); cur = []
        else:
            cur.append(c)
    if cur: out.append("".join(cur))
    return out

def collapse(text):
    return " ".join(words(text))

def _starts_sentence(c):
    return unicodedata.category(c) == "Lu" or ("0" <= c <= "9") or c in OPENERS

def _is_abbreviation(line, i):
    a = i
    while a > 0 and not is_ws(line[a - 1]): a -= 1
    tok = line[a:i]
    k = 0
    while k < len(tok) and not (tok[k].isascii() and tok[k].isalnum()): k += 1
    tok = "".join(chr(ord(c) + 32) if "A" <= c <= "Z" else c for c in tok[k:])   # ASCII lower case
    if not tok: return False
    if tok in ABBREVIATIONS: return True
    parts = tok.split(".")
    return all(len(p) == 1 and "a" <= p <= "z" for p in parts)

def split_sentences(line):
    out, start, i, n = [], 0, 0, len(line)
    while i < n:
        if line[i] not in TERMINATORS:
            i += 1; continue
        j = i
        while j + 1 < n and line[j + 1] in TERMINATORS: j += 1
        k = j
        while k + 1 < n and line[k + 1] in CLOSERS: k += 1
        if k + 1 < n and is_ws(line[k + 1]):
            m = k + 1
            while m < n and is_ws(line[m]): m += 1
            if m < n and _starts_sentence(line[m]) and not (i == j and line[i] == "." and _is_abbreviation(line, i)):
                out.append(line[start:k + 1]); start = m; i = m
                continue
        i = j + 1
    out.append(line[start:])
    return out

def sentences_of(text):
    out = []
    for line in re.split(r"[\n\r]", text):
        if not words(line): continue
        for s in split_sentences(line):
            s = collapse(s)
            if s: out.append(s)
    return out

def split_passages(text):
    passages = []   # [text, word count]
    def close(cur, count):
        if count < MIN_WORDS and passages and passages[-1][1] + count <= MAX_WORDS:
            passages[-1][0] += " " + " ".join(cur); passages[-1][1] += count
        else:
            passages.append([" ".join(cur), count])
    cur, count = [], 0
    for s in sentences_of(text):
        w = len(s.split(" "))
        if cur and count + w > MAX_WORDS:
            close(cur, count); cur, count = [], 0
        cur.append(s); count += w
        if count >= MIN_WORDS:
            close(cur, count); cur, count = [], 0
    if cur: close(cur, count)
    return [p[0] for p in passages]

# --------------------------------------------------------------------------------------------------------------------
# Wikipedia
# --------------------------------------------------------------------------------------------------------------------
HEADING = re.compile(r"^\s*(={2,6})\s*(.*?)\s*\1\s*$")
DROPPED_SECTIONS = {"see also", "references", "external links", "notes", "further reading", "bibliography", "sources", "citations",
                    "footnotes", "works cited", "general references", "cited sources", "explanatory notes", "notes and references",
                    "references and notes", "external links and references", "sources and references", "citations and notes"}
MATH = re.compile(r"\{\\(?:displaystyle|textstyle|scriptstyle|scriptscriptstyle)\b")

def strip_math(text):
    while True:
        m = MATH.search(text)
        if not m: return text
        depth, i = 0, m.start()
        while i < len(text):
            if text[i] == "{": depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0: break
            i += 1
        text = text[:m.start()] + text[i + 1:]

def clean_article(extract):
    """The article text without headings and the reference sections."""
    out, skip_level = [], None
    for line in strip_math(extract).splitlines():
        h = HEADING.match(line)
        if h:
            level = len(h.group(1))
            if skip_level is not None and level <= skip_level: skip_level = None
            if skip_level is None and h.group(2).lower() in DROPPED_SECTIONS: skip_level = level
            continue
        if skip_level is None: out.append(line)
    return "\n".join(out)

def api_get(params):
    """One request. On "too many requests" (429, 503) it waits as long as the answer's Retry-After says, then asks again."""
    q = urllib.parse.urlencode(params)
    while True:
        req = urllib.request.Request(API + "?" + q, headers={"User-Agent": UA})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (429, 503) and e.headers.get("Retry-After"):
                time.sleep(float(e.headers["Retry-After"])); continue
            raise

def fetch_article(title, cache):
    """{'title', 'revision', 'extract'} for the article, from the cache or Wikipedia; None when the page does not exist."""
    f = cache / (hashlib.sha1(title.encode()).hexdigest() + ".json")
    if f.exists():
        return json.loads(f.read_text())
    data = api_get({"action": "query", "prop": "extracts|revisions", "explaintext": 1, "exsectionformat": "wiki", "rvprop": "ids",
                    "redirects": 1, "titles": title, "format": "json", "formatversion": 2})
    page = data["query"]["pages"][0]
    if page.get("missing") or not page.get("extract"):
        return None
    art = {"title": page["title"], "revision": page["revisions"][0]["revid"], "extract": page["extract"]}
    f.write_text(json.dumps(art))
    return art

# --------------------------------------------------------------------------------------------------------------------
# Embedding: the settings of scripts/fixtures/recall-calibrate.py
# --------------------------------------------------------------------------------------------------------------------
SEP = "<#sep#>"

def _run_embedding(model, part):
    """The vectors of the texts, or None when llama-embedding refuses them (a text over the model's 512 tokens)."""
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "in.txt"
        p.write_text(SEP.join(part))
        r = subprocess.run(["llama-embedding", "-m", str(model), "--pooling", "cls", "--embd-normalize", "2",
                            "--embd-output-format", "array", "--embd-separator", SEP, "-f", str(p), "-ngl", "0", "-dev", "none",
                            "-t", str(THREADS), "-c", "512", "-b", "16384", "-ub", "16384"], capture_output=True, text=True, cwd=d)
    if r.returncode != 0 or "[[" not in r.stdout:
        return None
    vecs = json.loads(r.stdout[r.stdout.index("[["):])
    if len(vecs) != len(part) or any(len(v) != VECTOR_SIZE for v in vecs):
        raise RuntimeError(f"llama-embedding returned {len(vecs)} vectors for {len(part)} texts")
    return vecs

def embed_texts(model, texts, chunk=32):
    """A text the model refuses is embedded cut to its first half of words, until it is accepted (the phone cuts at 512 tokens)."""
    out = []
    for i in range(0, len(texts), chunk):
        part = texts[i:i + chunk]
        vecs = _run_embedding(model, part)
        if vecs is None:
            vecs = []
            for t in part:
                w = t.split(" ")
                v = _run_embedding(model, [t])
                while v is None:
                    if len(w) < 2: raise RuntimeError("llama-embedding refuses a text of one word")
                    w = w[:len(w) // 2]
                    v = _run_embedding(model, [" ".join(w)])
                vecs.append(v[0])
        out.extend(vecs)
    return out

def pack_vec(v):
    return struct.pack("<%df" % len(v), *v)

def unpack_vec(b):
    return list(struct.unpack("<%df" % (len(b) // 4), b))

def normalise(v):
    n = math.sqrt(sum(x * x for x in v)) or 1.0
    return [x / n for x in v]

def embed_cached(model, passages, cache):
    key = hashlib.sha1("\n".join(passages).encode()).hexdigest()
    f = cache / (key + ".vec")
    if f.exists() and f.stat().st_size == len(passages) * VECTOR_SIZE * 4:
        b = f.read_bytes()
        return [list(struct.unpack_from("<%df" % VECTOR_SIZE, b, i * VECTOR_SIZE * 4)) for i in range(len(passages))]
    vecs = embed_texts(model, passages)
    f.write_bytes(b"".join(pack_vec(v) for v in vecs))
    return vecs

# --------------------------------------------------------------------------------------------------------------------
# Pack file
# --------------------------------------------------------------------------------------------------------------------
SCHEMA = """
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE articles(id INTEGER PRIMARY KEY, title TEXT NOT NULL, url TEXT NOT NULL, license TEXT NOT NULL, revision INTEGER NOT NULL,
                      first_passage INTEGER NOT NULL, last_passage INTEGER NOT NULL, vector BLOB NOT NULL);
CREATE TABLE passages(id INTEGER PRIMARY KEY, text TEXT NOT NULL, vector BLOB NOT NULL);
"""

def article_url(title):
    return "https://en.wikipedia.org/wiki/" + urllib.parse.quote(title.replace(" ", "_"), safe="_(),:'!*-.~")

def write_pack(path, pack_id, title, data_date, arts, model_version):
    """arts: [{'title', 'revision', 'passages': [text], 'vectors': [[float]]}] in article order."""
    path = pathlib.Path(path)
    if path.exists(): path.unlink()
    db = sqlite3.connect(path)
    db.executescript(SCHEMA)
    n_pass = 0
    for i, a in enumerate(arts, 1):
        first = n_pass + 1
        db.executemany("INSERT INTO passages(id, text, vector) VALUES (?, ?, ?)",
                       [(first + k, t, pack_vec(v)) for k, (t, v) in enumerate(zip(a["passages"], a["vectors"]))])
        n_pass += len(a["passages"])
        avg = normalise([sum(v[d] for v in a["vectors"]) for d in range(VECTOR_SIZE)])
        db.execute("INSERT INTO articles(id, title, url, license, revision, first_passage, last_passage, vector) VALUES (?,?,?,?,?,?,?,?)",
                   (i, a["title"], article_url(a["title"]), LICENSE, a["revision"], first, n_pass, pack_vec(avg)))
    db.executemany("INSERT INTO meta(key, value) VALUES (?, ?)", [
        ("format_version", str(FORMAT_VERSION)), ("pack_id", pack_id), ("title", title), ("model_name", MODEL_NAME),
        ("model_version", model_version), ("vector_size", str(VECTOR_SIZE)), ("data_date", data_date),
        ("article_count", str(len(arts))), ("passage_count", str(n_pass))])
    db.commit()
    db.execute("VACUUM")
    db.close()

def installed_size(pack_path, tmp):
    """The pack's size once installed: its rows in tables laid out as the phone's search file lays them out (a `vectors` table
    with the same columns and a `search` FTS5 table with the same keyword settings), measured, then deleted."""
    f = pathlib.Path(tmp) / "installed.sqlite"
    if f.exists(): f.unlink()
    out = sqlite3.connect(f)
    out.executescript("""
        CREATE TABLE vectors(kind TEXT NOT NULL, ref TEXT NOT NULL, model TEXT NOT NULL, dim INTEGER NOT NULL, seq INTEGER,
                             vec BLOB NOT NULL, PRIMARY KEY(kind, ref, model));
        CREATE INDEX vectors_seq ON vectors(kind, seq);
        CREATE VIRTUAL TABLE search USING fts5(text, kind UNINDEXED, ref UNINDEXED, ts UNINDEXED, tokenize='porter unicode61');
        CREATE TABLE articles(id INTEGER PRIMARY KEY, title TEXT NOT NULL, url TEXT NOT NULL, license TEXT NOT NULL, revision INTEGER NOT NULL,
                              first_passage INTEGER NOT NULL, last_passage INTEGER NOT NULL);""")
    src = sqlite3.connect(pack_path)
    out.execute("BEGIN")
    for pid, text, vec in src.execute("SELECT id, text, vector FROM passages ORDER BY id"):
        out.execute("INSERT INTO search(rowid, text, kind, ref, ts) VALUES (?, ?, 'passage', ?, 0)", (pid, text, str(pid)))
        out.execute("INSERT INTO vectors(kind, ref, model, dim, seq, vec) VALUES ('passage', ?, ?, ?, ?, ?)", (str(pid), MODEL_NAME, VECTOR_SIZE, pid, vec))
    for aid, title, url, lic, rev, first, last, vec in src.execute("SELECT id, title, url, license, revision, first_passage, last_passage, vector FROM articles"):
        out.execute("INSERT INTO articles VALUES (?,?,?,?,?,?,?)", (aid, title, url, lic, rev, first, last))
        out.execute("INSERT INTO vectors(kind, ref, model, dim, seq, vec) VALUES ('article', ?, ?, ?, ?, ?)", (str(aid), MODEL_NAME, VECTOR_SIZE, aid, vec))
    out.commit()
    out.execute("VACUUM")
    out.close(); src.close()
    size = f.stat().st_size
    f.unlink()
    return size

def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""): h.update(b)
    return h.hexdigest()

def catalog_entry(pack_path, pack_id, title, data_date, n_art, model_version, installed):
    return {"id": pack_id, "title": title, "articles": n_art,
            "downloadBytes": os.path.getsize(pack_path), "installedBytes": installed, "sha256": sha256_file(pack_path),
            "formatVersion": FORMAT_VERSION, "modelName": MODEL_NAME, "modelVersion": model_version, "vectorSize": VECTOR_SIZE,
            "dataDate": data_date,
            "url": f"https://github.com/{REPO}/releases/download/{RELEASE_TAG}/{pack_id}.vkp"}

# --------------------------------------------------------------------------------------------------------------------
def check_model(model):
    sha = sha256_file(model)
    if sha != MODEL_SHA256:
        sys.exit(f"{model} is not the app's search model file (sha256 {sha}, the app expects {MODEL_SHA256})")
    return sha

def cmd_build(a):
    model_version = check_model(a.model)
    cache = pathlib.Path(a.cache); cache.mkdir(parents=True, exist_ok=True)
    out = pathlib.Path(a.out); out.mkdir(parents=True, exist_ok=True)
    if a.lists:
        lists = json.loads(pathlib.Path(a.lists).read_text())
        pk = next(p for p in lists["packs"] if p["id"] == a.pack)
        pack_id, title, titles, data_date = pk["id"], pk["title"], pk["articles"], lists["date"]
    else:
        pack_id, title, titles, data_date = a.id, a.title, a.titles.split("|"), datetime.date.today().isoformat()
    arts, skipped = [], []
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        pending = []   # (future, art)
        def finish(upto):
            while len(pending) > upto:
                fut, art, passages = pending.pop(0)
                art["vectors"] = fut.result()
                arts.append(art)
        for i, t in enumerate(titles, 1):
            art = fetch_article(t, cache)
            if not art: skipped.append(t); continue
            passages = split_passages(clean_article(art["extract"]))
            if not passages: skipped.append(t); continue
            rec = {"title": art["title"], "revision": art["revision"], "passages": passages}
            pending.append((pool.submit(embed_cached, a.model, passages, cache), rec, passages))
            finish(WORKERS * 2)
            if i % 50 == 0: print(f"{pack_id}: {i}/{len(titles)} articles, {int(time.time() - t0)} s", flush=True)
        finish(0)
    seen, uniq = set(), []
    for r in arts:   # two titles can be redirects to one article
        if r["title"] in seen: continue
        seen.add(r["title"]); uniq.append(r)
    arts = uniq
    pack = out / (pack_id + ".vkp")
    write_pack(pack, pack_id, title, data_date, arts, model_version)
    n_pass = sum(len(r["passages"]) for r in arts)
    with tempfile.TemporaryDirectory() as tmp:
        installed = installed_size(pack, tmp)
    entry = catalog_entry(pack, pack_id, title, data_date, len(arts), model_version, installed)
    (out / (pack_id + ".catalog.json")).write_text(json.dumps(entry, indent=1))
    print(json.dumps(entry, indent=1))
    if skipped: print("skipped (no page or no text): " + ", ".join(skipped))

def cmd_verify(a):
    """Every pack opens; counts match `meta`; the hash matches the catalog; a sample of vectors matches a fresh embedding; the passages
    follow the splitter (the fixture, and the cached article text when the cache is given)."""
    fails = []
    def fail(pack, msg): fails.append(f"{pack}: {msg}"); print("FAIL", pack, msg)
    fx = json.loads(pathlib.Path(a.fixture).read_text())
    for c in fx["cases"]:
        if split_passages(c["text"]) != c["passages"]: fail("splitter", "fixture case '%s' differs" % c["name"])
    catalog = {}
    if a.catalog:
        catalog = {e["id"]: e for e in json.loads(pathlib.Path(a.catalog).read_text())["packs"]}
    model_version = check_model(a.model)
    for p in a.packs:
        p = pathlib.Path(p)
        db = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        meta = dict(db.execute("SELECT key, value FROM meta"))
        n_art = db.execute("SELECT count(*) FROM articles").fetchone()[0]
        n_pass = db.execute("SELECT count(*) FROM passages").fetchone()[0]
        if int(meta["article_count"]) != n_art: fail(p.name, f"meta says {meta['article_count']} articles, the table has {n_art}")
        if int(meta["passage_count"]) != n_pass: fail(p.name, f"meta says {meta['passage_count']} passages, the table has {n_pass}")
        if meta["format_version"] != str(FORMAT_VERSION) or meta["model_name"] != MODEL_NAME or meta["model_version"] != model_version \
                or meta["vector_size"] != str(VECTOR_SIZE):
            fail(p.name, "meta does not match the app's search model and pack format")
        if p.stem != meta["pack_id"]: fail(p.name, "file name is not the pack id")
        e = catalog.get(meta["pack_id"])
        if a.catalog:
            if not e: fail(p.name, "not in the catalog")
            else:
                if e["sha256"] != sha256_file(p): fail(p.name, "hash differs from the catalog")
                if e["downloadBytes"] != p.stat().st_size: fail(p.name, "size differs from the catalog")
                for k, v in (("articles", n_art), ("formatVersion", FORMAT_VERSION), ("modelName", MODEL_NAME),
                             ("modelVersion", model_version), ("vectorSize", VECTOR_SIZE)):
                    if e[k] != v: fail(p.name, f"catalog {k} {e[k]} differs from {v}")
        # article ranges tile the passages, and the passages' own shape
        rows = list(db.execute("SELECT id, first_passage, last_passage, title, revision FROM articles ORDER BY id"))
        expect = 1
        for aid, first, last, _, _ in rows:
            if first != expect or last < first: fail(p.name, f"article {aid} passage range {first}-{last} does not follow the one before"); break
            expect = last + 1
        if rows and expect != n_pass + 1: fail(p.name, "article ranges do not cover every passage")
        for pid, text in db.execute("SELECT id, text FROM passages"):
            n = len(text.split(" "))
            if text != collapse(text) or not text or (n > MAX_WORDS and len(sentences_of(text)) > 1):
                fail(p.name, f"passage {pid} breaks the splitter's shape"); break
        # vectors: unit length, and a sample equal to a fresh embedding
        step = max(1, n_pass // a.sample)
        sample = [(pid, text, vec) for pid, text, vec in db.execute("SELECT id, text, vector FROM passages WHERE (id - 1) % ? = 0", (step,))][:a.sample]
        fresh = embed_texts(a.model, [t for _, t, _ in sample])
        worst = 1.0
        for (pid, _, vec), f in zip(sample, fresh):
            v = unpack_vec(vec)
            if abs(sum(x * x for x in v) - 1) > 1e-3: fail(p.name, f"vector {pid} is not unit length")
            worst = min(worst, sum(x * y for x, y in zip(v, f)))
        if worst < 0.999: fail(p.name, f"a stored vector differs from a fresh embedding (closeness {worst:.5f})")
        for aid, first, last, title, rev in rows[:a.sample]:   # article vector = normalised mean of its passage vectors
            pv = [unpack_vec(b) for (b,) in db.execute("SELECT vector FROM passages WHERE id BETWEEN ? AND ?", (first, last))]
            mean = normalise([sum(v[d] for v in pv) for d in range(VECTOR_SIZE)])
            av = unpack_vec(db.execute("SELECT vector FROM articles WHERE id = ?", (aid,)).fetchone()[0])
            if sum(x * y for x, y in zip(mean, av)) < 0.99999: fail(p.name, f"article {aid} vector is not the mean of its passages")
        # passages equal the splitter's output on the cached article text
        checked = 0
        if a.cache:
            cache = pathlib.Path(a.cache)
            for aid, first, last, title, rev in rows:
                art = None
                f = cache / (hashlib.sha1(title.encode()).hexdigest() + ".json")
                if f.exists(): art = json.loads(f.read_text())
                else:
                    for cf in cache.glob("*.json"):
                        c = json.loads(cf.read_text())
                        if c["title"] == title and c["revision"] == rev: art = c; break
                if not art: continue
                stored = [t for (t,) in db.execute("SELECT text FROM passages WHERE id BETWEEN ? AND ? ORDER BY id", (first, last))]
                if stored != split_passages(clean_article(art["extract"])): fail(p.name, f"article '{title}' passages differ from the splitter's"); break
                checked += 1
        print(f"{p.name}: {n_art} articles, {n_pass} passages, {len(sample)} vectors re-embedded (closest {worst:.6f}), {checked} articles re-split")
    if fails: sys.exit(1)
    print("OK")

def cmd_catalog(a):
    entries = [json.loads(pathlib.Path(p).read_text()) for p in a.entries]
    dst = pathlib.Path(a.out)
    have = {e["id"]: e for e in json.loads(dst.read_text())["packs"]} if dst.exists() else {}
    for e in entries: have[e["id"]] = e
    order = ["general", "people", "history", "geography", "arts", "everyday-life", "philosophy-and-religion",
             "society-and-social-sciences", "biology-and-health-sciences", "physical-sciences", "mathematics", "technology"]
    packs = sorted(have.values(), key=lambda e: (order.index(e["id"]) if e["id"] in order else 99, e["id"]))
    dst.write_text(json.dumps({"format": FORMAT_VERSION, "packs": packs}, indent=1) + "\n")

def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("--model", required=True); b.add_argument("--cache", required=True); b.add_argument("--out", required=True)
    b.add_argument("--lists"); b.add_argument("--pack"); b.add_argument("--id"); b.add_argument("--title"); b.add_argument("--titles")
    v = sub.add_parser("verify")
    v.add_argument("--model", required=True); v.add_argument("--fixture", required=True); v.add_argument("--catalog"); v.add_argument("--cache")
    v.add_argument("--sample", type=int, default=40); v.add_argument("packs", nargs="+")
    c = sub.add_parser("catalog")
    c.add_argument("--out", required=True); c.add_argument("entries", nargs="+")
    a = ap.parse_args()
    if a.cmd == "build" and not ((a.lists and a.pack) or (a.id and a.title and a.titles)):
        sys.exit("build needs --lists and --pack, or --id, --title and --titles")
    {"build": cmd_build, "verify": cmd_verify, "catalog": cmd_catalog}[a.cmd](a)

if __name__ == "__main__":
    main()
