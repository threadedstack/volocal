# Shapes the saved LLM Context responses with the plan's web rule and writes numbers only (no response text).
# usage: python3 -I score.py <questions.json> <raw-dir> <dir of splitter.py> <bge.gguf> <work-dir> <out.json>
import json, os, re, subprocess, sys
qfile, rawdir, splitdir, gguf, workdir, outfile = sys.argv[1:7]
sys.dont_write_bytecode = True
sys.path.insert(0, splitdir)
import splitter as m
STOP = set("""a about after again all also am an and any are as at be because been before being but by can could did do does doing don for from had has
have having he her here hers him his how i if in into is it its just ll me more most my no not now of on once only or other our out over own re s same she should so some such t than that the
their them then there these they this those to too under until up ve very was we were what when where which while who whom why will with would you your yours tell know remember say said please""".split())
def terms(text):
    seen = []
    for w in re.split(r"[^0-9A-Za-zÀ-￿]+", text.lower()):
        if w and w not in STOP and w not in seen: seen.append(w)
    return seen
def unusable(s):
    s = s.strip()
    if not s: return True
    if s[0] in "{[":
        try: json.loads(s); return True
        except Exception: pass
    return s.count("|") >= 4 or s.count("\t") >= 4
SEP = "<#sep#>"; PREFIX = "Represent this sentence for searching relevant passages: "
def embed(texts):
    out = []
    for i in range(0, len(texts), 400):
        fn = os.path.join(workdir, "_embed_in.txt")
        open(fn, "w", encoding="utf-8").write(SEP.join(t.replace("\n", " ").replace(SEP, " ") for t in texts[i:i+400]))
        r = subprocess.run(["/opt/homebrew/bin/llama-embedding", "-m", gguf, "--pooling", "cls", "--embd-normalize", "2", "--embd-output-format", "array",
                            "--embd-separator", SEP, "-f", fn, "-ngl", "0"], capture_output=True, text=True)
        os.remove(fn)
        o = r.stdout
        if "[[" not in o: sys.exit(r.stderr[-800:])
        out += json.loads(o[o.index("[["):])
    assert len(out) == len(texts), (len(out), len(texts))
    return out
def dot(a, b): return sum(x * y for x, y in zip(a, b))

Q = json.load(open(qfile)); data = {}; counts = {}; allp = []
for i, item in enumerate(Q):
    d = json.loads(open(os.path.join(rawdir, f"{i:02d}.json"), "rb").read())
    pgs = [[s for s in g.get("snippets", []) if isinstance(s, str)] for g in d.get("grounding", {}).get("generic", [])[:3]]
    P = []; c = dict(pages=len(pgs), snippets=0, unusable=0, passages=0, over55=0, under20=0)
    for pi, snips in enumerate(pgs):
        for s in snips:
            c["snippets"] += 1
            if unusable(s): c["unusable"] += 1; continue
            for p in m.passages(s):
                c["passages"] += 1; w = len(p.split())
                if w > 55: c["over55"] += 1; continue
                if w < 20: c["under20"] += 1
                P.append((pi, p, w))
    data[i] = P; counts[i] = c; allp += [p for _, p, _ in P]
    rx = re.compile(item["a"], re.I) if item["a"] else None
    c["raw_has_answer"] = bool(rx and rx.search(" ".join(s for ss in pgs for s in ss))) if rx else None
uniq = sorted(set(allp)); vec = dict(zip(uniq, embed(uniq))); qv = embed([PREFIX + it["q"] for it in Q])

def pick(i, floor, k):
    """One result per page, in Brave's page order: (page, closeness, query words held, words). k = how many of the page's passages
    with the most query words are embedded (1 = the rule taken)."""
    qt = terms(Q[i]["q"]); by = {}
    for pi, p, w in data[i]:
        if w < floor: continue
        pt = set(terms(p)); by.setdefault(pi, []).append((sum(1 for t in qt if t in pt), p, w))
    res = []
    for pi in sorted(by):
        top = [x for x in sorted(by[pi], key=lambda x: -x[0])[:k] if x[0] > 0]   # stable: the first passage wins a tie
        if not top: continue
        h, p, w = max(top, key=lambda x: dot(qv[i], vec[x[1]]))
        res.append((pi, dot(qv[i], vec[p]), h, w, p))
    return res

rows = []
for floor in (0, 20):
    for k in (1, 5):
        for i, it in enumerate(Q):
            rx = re.compile(it["a"], re.I) if it["a"] else None
            res = pick(i, floor, k)
            rows.append(dict(i=i, kind=it["k"], floor=floor, k=k, **counts[i],
                results=[dict(page=pi, closeness=round(c, 4), query_words=h, words=w,
                              has_answer=bool(rx.search(p)) if rx else None,
                              has_year=bool(re.search(r"\b(19|20)\d\d\b", p))) for pi, c, h, w, p in res]))
json.dump(rows, open(outfile, "w"), indent=1)
