#!/usr/bin/env python3
"""Calibrates the two recall thresholds (context plan 4.10) from the T03 seed and writes the evidence file.

  recall-calibrate.py <bge-small gguf> <evidence json>

The cosine is the app's: bge-small-en-v1.5 (CLS pooling, L2-normalised), the query with its search prefix, the saved
turns without. The text score is the app's: FTS5 with the porter/unicode61 tokenizer, the query built from the same
terms, `textScore = -bm25(row) / m` with `m` the number of distinct query terms the row matches. Both are computed over
the same rows the phone searches (every saved turn, user and assistant).
A positive is the score the saved turn a question is about gets; a negative is the best score any saved turn gets for an
utterance that is about none of them. Each threshold is the middle of the gap between the two when they separate, else
the value that classifies the most of them correctly.
"""
import sys
sys.dont_write_bytecode = True
import hashlib, importlib.util, json, pathlib, re, sqlite3, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("seed", ROOT / "scripts/fixtures/recall-seed.py")
seed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(seed)

QUERY_PREFIX = re.search(r'queryPrefix = "([^"]+)"', (ROOT / "Volocal/Memory/EmbedderModel.swift").read_text()).group(1)
MODEL_ID = re.search(r'modelID = "([^"]+)"', (ROOT / "Volocal/Memory/EmbedderModel.swift").read_text()).group(1)
SRC = (ROOT / "Volocal/Memory/TimelineSearch.swift").read_text()
STOP = set(re.findall(r'"([a-z]+)"', re.search(r"stopWords: Set<String> = \[(.*?)\n    \]", SRC, re.S).group(1)))

# The saved turn each paraphrase asks about (a word of it), in the order of seed.RELATED.
TARGET = ["garage", "beagle", "cilantro", "wedding", "garage", "cilantro", "beagle", "hospital", "dentist", "Lisbon", "marathon",
          "Radiohead", "rent", "penicillin", "Subaru", "wedding", "cilantro", "beagle"]

def terms(text):
    seen, out = set(), []
    for w in re.split(r"[^0-9a-z]+", text.lower()):
        if w and w not in STOP and w not in seen:
            seen.add(w); out.append(w)
    return out

def embed(gguf, texts):
    with tempfile.TemporaryDirectory() as d:
        sep = "<#sep#>"
        r = subprocess.run(["llama-embedding", "-m", gguf, "--pooling", "cls", "--embd-normalize", "2", "--embd-output-format", "array",
                            "--embd-separator", sep, "-p", sep.join(texts), "-ngl", "0"],
                           capture_output=True, text=True, cwd=d)
    return json.loads(r.stdout[r.stdout.index("[["):])

def main(gguf, dst):
    rows = []   # (seq, role, text)
    for role, text, _ in seed.saved():
        rows.append((len(rows) + 1, role, text))
    db = sqlite3.connect(":memory:")
    db.execute("CREATE VIRTUAL TABLE search USING fts5(text, ref UNINDEXED, tokenize='porter unicode61')")
    for s, _, t in rows: db.execute("INSERT INTO search(text, ref) VALUES (?, ?)", (t, str(s)))
    stored = embed(gguf, [t for _, _, t in rows])
    cos = lambda a, b: sum(x * y for x, y in zip(a, b))

    def text_scores(q):
        ts = terms(q)
        if not ts: return {}
        def m(i, t): return '"%s"*' % t if i == len(ts) - 1 else '"%s"' % t
        sets = [{int(r[0]) for r in db.execute("SELECT ref FROM search WHERE search MATCH ?", (m(i, t),))} for i, t in enumerate(ts)]
        match = " OR ".join(m(i, t) for i, t in enumerate(ts))
        out = {}
        for ref, rank in db.execute("SELECT ref, bm25(search) FROM search WHERE search MATCH ?", (match,)):
            n = sum(int(ref) in s for s in sets)
            out[int(ref)] = -rank / n
        return out

    queries = [q for q in seed.RELATED] + [q for q, _ in seed.EXACT] + seed.UNRELATED
    qv = embed(gguf, [QUERY_PREFIX + q for q in queries])
    pos_cos, pos_text, neg_cos, neg_text, detail = [], [], [], [], []
    def row_of(word):   # the exchange a question is about: the user turn and the reply after it
        s = next(s for s, role, t in rows if role == "user" and word.lower() in t.lower())
        return (s, s + 1)
    for i, q in enumerate(queries):
        c = {s: cos(qv[i], stored[s - 1]) for s, _, _ in rows}
        t = text_scores(q)
        if i < len(seed.RELATED): kind, target = "paraphrase", row_of(TARGET[i])
        elif i < len(seed.RELATED) + len(seed.EXACT): kind, target = "exact", row_of(seed.EXACT[i - len(seed.RELATED)][1])
        else: kind, target = "unrelated", None
        e = {"query": q, "kind": kind, "bestCosine": round(max(c.values()), 3), "bestTextScore": round(max(t.values(), default=0.0), 3)}
        if target:
            tc, tt = max(c[r] for r in target), max(t.get(r, 0.0) for r in target)
            e.update(targetCosine=round(tc, 3), targetTextScore=round(tt, 3))
            pos_cos.append(tc)
            if kind == "exact": pos_text.append(tt)
        else:
            neg_cos.append(max(c.values())); neg_text.append(max(t.values(), default=0.0))
        detail.append(e)

    def best_cut(pos, neg, correct, key=lambda v: v):
        """The cut that classifies the most correctly; among equals the highest (a wrong snippet misleads more than a missed one)."""
        values = sorted({key(v) for v in pos + neg})
        cuts = [(lo + hi) / 2 for lo, hi in zip(values, values[1:])] + [values[-1] + 1]
        score = lambda t: sum(correct(p, t, True) for p in pos) + sum(correct(n, t, False) for n in neg)
        top = max(score(t) for t in cuts)
        return max(t for t in cuts if score(t) == top), top, len(pos) + len(neg)
    ct, cok, cn = best_cut(pos_cos, neg_cos, lambda v, t, positive: (v >= t) == positive)
    tt, tok, tn = best_cut(pos_text, neg_text, lambda v, t, positive: (v >= t) == positive)
    passing = lambda kind, f: [e["query"] for e in detail if e["kind"] in kind and f(e)]
    res = {"source": "llama-embedding (CPU) and SQLite FTS5 on the Mac, the same model file the phone downloads; the phone's own scores are checked against these cuts by validation/t03.sh",
           "embedder": {"id": MODEL_ID, "file": "bge-small-en-v1.5-q8_0.gguf", "sha256": hashlib.sha256(open(gguf, "rb").read()).hexdigest()},
           "savedTurns": len(rows), "cosineThreshold": round(ct, 3), "textThreshold": round(tt, 3),
           "cosine": {"classified": f"{cok}/{cn}", "positivesMin": round(min(pos_cos), 3), "negativesMax": round(max(neg_cos), 3)},
           "text": {"classified": f"{tok}/{tn}", "positivesMin": round(min(pos_text), 3), "negativesMax": round(max(neg_text), 3),
                    "unrelatedAboveCut": passing(["unrelated"], lambda e: e["bestTextScore"] >= tt),
                    "exactBelowCut": passing(["exact"], lambda e: e["targetTextScore"] < tt),
                    "exactBelowCosineCut": passing(["exact"], lambda e: e["targetCosine"] < ct)},
           "unrelatedAboveCosineCut": passing(["unrelated"], lambda e: e["bestCosine"] >= ct),
           "pairsBelowCosineCut": passing(["paraphrase"], lambda e: e["targetCosine"] < ct),
           "queries": detail}
    json.dump(res, open(dst, "w"), indent=1)
    print(json.dumps({k: res[k] for k in ("cosineThreshold", "textThreshold", "cosine", "text")}, indent=1))
    for e in detail: print(e)

main(sys.argv[1], sys.argv[2])
