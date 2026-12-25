#!/usr/bin/env python3
"""Evaluates candidate recall gates on an enlarged calibration set (context plan 4.10, decision 14).

  recall-rules.py <bge-small gguf> <results json>

Mac, the phone's embedding model (same file, CLS pooling, L2-normalised), SQLite FTS5 with the app's tokenizer and query terms.
Positives: a question about a saved exchange; it is accepted when the gate lets a row of that exchange through. Unrelated: an
utterance that is about none of the saved exchanges; it is accepted (a failure) when the gate lets any saved row through.
Every fitted cut is the smallest value that lets no unrelated utterance through; it is then judged on held-out halves
(30 random 50/50 splits of the positives and of the unrelated: fit on one half, count on the other).
"""
import sys
sys.dont_write_bytecode = True
import importlib.util, json, math, pathlib, random, re, sqlite3, statistics, subprocess

ROOT = pathlib.Path(__file__).resolve().parents[2]
def load(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts/fixtures" / file)
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m
seed = load("seed", "recall-seed.py")
src = open(ROOT / "scripts/fixtures/recall-calibrate.py").read().replace("main(sys.argv[1], sys.argv[2])", "")
cal = {"__file__": str(ROOT / "scripts/fixtures/recall-calibrate.py"), "__name__": "cal"}
exec(compile(src, "cal", "exec"), cal)
terms, embed, QP = cal["terms"], cal["embed"], cal["QUERY_PREFIX"]

EXTRA = [
    ("My cousin Anselm lives in Gdansk.", "Gdansk is a beautiful port city."),
    ("Our cat Pepper is afraid of the vacuum.", "Cats often hate loud machines."),
    ("My locker combination is 27 14 9.", "I'll keep it safe."),
    ("Dr. Okonkwo is my cardiologist.", "Good to know who your doctor is."),
    ("The wifi password at home is sunflower88.", "Noted."),
    ("I'm learning the cello.", "The cello has a warm sound."),
    ("My flight to Denver leaves at 6:40 on Friday.", "Safe travels."),
    ("Last weekend I drove out to the lake with my brother Tomasz and we spent most of the afternoon fixing the old wooden dock, replacing rotten boards, painting the railings and arguing about whether to buy a new boat motor before the summer season starts.", "That sounds like a productive weekend."),
    ("At the family dinner on Sunday my grandmother Wilhelmina told the story of how she met my grandfather at a train station in Vienna in 1962 while both were waiting for delayed trains.", "What a lovely story."),
    ("I have been thinking about switching careers, maybe moving from accounting into teaching mathematics at a high school, and my friend Priyanka said the certification takes about eighteen months.", "That is a big decision."),
    ("Our neighbours the Kowalskis are throwing a barbecue next Saturday and I promised to bring a potato salad and a bottle of lemonade for the kids.", "Sounds fun."),
    ("The plumber, Mr. Henderson, said the leak under the bathroom sink needs a new valve and he will come back on Thursday morning with the part.", "Good to have it sorted."),
    ("My daughter Ingrid just got her driving licence and she is already asking to borrow the car every evening.", "Congratulations to her."),
    ("I had a long meeting at the office and I'm tired.", "Rest up."),
    ("The weather was sunny this morning but it rained after lunch.", "Spring weather is unpredictable."),
    ("I'm bored of this show.", "Try something else."),
    ("We played cards after dinner and had a great time.", "Sounds fun."),
    ("I read a chapter of my novel before bed.", "Reading is relaxing."),
    ("The sky looked orange at sunset.", "Beautiful."),
    ("Good morning, I made coffee.", "Enjoy it."),
    ("I love cooking pasta with fresh basil.", "Basil is wonderful."),
    ("My phone battery died again.", "Time for a charger."),
    ("I watched a funny video about cats.", "Cats are entertaining."),
    ("Can you remind me to water the plants?", "Sure."),
    ("I went for a walk in the park today.", "Fresh air helps."),
]
# (query, kind, a word of the saved user turn it is about)
POS = [(q, "exact", w) for q, w in [
    ("Anselm", "anselm"), ("Gdansk", "gdansk"), ("Pepper", "pepper"), ("27 14 9", "locker"), ("Okonkwo", "okonkwo"), ("sunflower88", "sunflower88"),
    ("cello", "cello"), ("Denver", "denver"), ("Tomasz", "tomasz"), ("Wilhelmina", "wilhelmina"), ("Vienna", "vienna"), ("Priyanka", "priyanka"),
    ("Kowalskis", "kowalskis"), ("Henderson", "henderson"), ("Ingrid", "ingrid"), ("Zbigniew?", "zbigniew"), ("4471", "4471"), ("Biscuit", "biscuit"),
    ("Radiohead?", "radiohead"), ("penicillin", "penicillin"), ("Lisbon", "lisbon"), ("Subaru Outback", "subaru"), ("cilantro", "cilantro"),
    ("Dana", "dana"), ("code", "4471"), ("What's Zbigniew's number?", "zbigniew"), ("Where does Anselm live?", "anselm"),
    ("What is Pepper afraid of?", "pepper"), ("Who is Dr. Okonkwo?", "okonkwo"), ("What time is my Denver flight?", "denver"),
    ("Who is Wilhelmina?", "wilhelmina"), ("What did Priyanka say?", "priyanka"), ("What are the Kowalskis doing?", "kowalskis"),
    ("What did Mr. Henderson say about the sink?", "henderson"), ("Does Ingrid have a licence?", "ingrid"), ("What's the wifi password?", "sunflower88")]] + [
    (q, "paraphrase", w) for q, w in [
    ("Which city does my cousin live in?", "anselm"), ("What is my cat scared of?", "pepper"), ("What's my locker combination?", "locker"),
    ("Who is my heart doctor?", "okonkwo"), ("What instrument am I learning?", "cello"), ("When does my plane to Colorado leave?", "denver"),
    ("What did I do at the lake?", "tomasz"), ("How did my grandparents meet?", "wilhelmina"), ("What career change am I considering?", "priyanka"),
    ("What am I bringing to the barbecue?", "kowalskis"), ("Who is coming to fix my sink?", "henderson"), ("What does my daughter want to borrow?", "ingrid"),
    ("What number opens the garage?", "4471"), ("What do I call my beagle?", "biscuit"), ("Is there a food I can't stand?", "cilantro"),
    ("When is Dana getting married?", "dana"), ("Which herb do I hate?", "cilantro"), ("Where do I work now?", "hospital"), ("When do I see the dentist?", "dentist"),
    ("Where are we going for our anniversary?", "lisbon"), ("What race am I training for?", "marathon"), ("Which band do I love?", "radiohead"),
    ("How much is my rent going up?", "rent"), ("What medicine am I allergic to?", "penicillin"), ("What kind of car do I drive?", "subaru")]]
UNREL = seed.UNRELATED + [
    "Hello!", "Hi there", "Hey, how are you?", "Good evening", "Good night", "See you later", "Thanks!", "Thank you so much", "Goodbye", "What's up?",
    "I'm so happy today", "I feel sad", "I'm really angry", "I'm nervous about tomorrow", "I'm sleepy", "I feel great", "I'm stressed", "I'm excited!",
    "I'm a little anxious", "I feel lonely", "How's the weather?", "Tell me something interesting", "What do you think about robots?", "Do you like music?",
    "What's your favourite colour?", "Can you help me think?", "Let's talk about space", "What is the meaning of life?", "Tell me a fun fact",
    "How tall is Mount Everest?", "Should I wear a coat today?", "What's a good recipe for dinner?", "Where can I buy a new phone?", "How do I water a cactus?",
    "What's the best way to read faster?", "Is it going to rain tomorrow?", "What colour is the sunset on Mars?", "How long does it take to boil an egg?",
    "Can you recommend a book?", "What is a good game to play with kids?", "Why do cats purr?", "How do I make potato salad?", "Who won the match last night?",
    "What does a plumber charge?", "Is the cello hard to learn?", "How far is Denver from Chicago?",
    "How many continents are there?", "What is the boiling point of water?", "Who wrote Hamlet?", "Explain photosynthesis.", "What is the speed of light?",
    "How do vaccines work?", "Who painted the Mona Lisa?", "What is the tallest animal?", "How many days are in a leap year?", "What is the largest ocean?",
    "Why do we dream?", "What is an eclipse?", "How does a battery work?", "Name three primary colours.", "What is the square root of 144?",
    "Who invented the telephone?", "What causes thunder?", "How do magnets work?", "What is a haiku?", "Translate hello into Spanish.",
    "How big is Jupiter?", "What is inflation?", "Summarise the plot of Romeo and Juliet.", "What does DNA stand for?", "How do bees make honey?"]
# Utterances that look unrelated but ARE about a saved turn (same thing: a topic, entity or situation the user already told); they are
# neither positives nor unrelated in the counts and are listed in the results.
RELABEL = {
    "I'm bored.": "I'm bored of this show.", "Good morning!": "Good morning, I made coffee.", "I love sunny days.": "The weather was sunny this morning",
    "That's really funny.": "I watched a funny video about cats.", "I had a long day at work.": "I had a long meeting at the office",
    "Do you like music?": "Do you like jazz? / my favourite band is Radiohead", "Tell me something interesting": "Tell me something interesting about octopuses.",
    "Is the cello hard to learn?": "I'm learning the cello.", "How far is Denver from Chicago?": "My flight to Denver leaves at 6:40 on Friday.",
    "How do I water a cactus?": "Can you remind me to water the plants?", "Why do cats purr?": "I watched a funny video about cats.",
    "What colour is the sunset on Mars?": "The sky looked orange at sunset.", "Why is the sky blue?": "The sky looked orange at sunset.",
    "How's the weather?": "The weather was sunny this morning but it rained", "Is it going to rain tomorrow?": "it rained after lunch / the weather was rainy this week",
    "What's a good recipe for dinner?": "I think I'll make pasta for dinner.", "How do I make potato salad?": "I promised to bring a potato salad",
    "What should I read next?": "I read a chapter of my novel before bed.", "What's the best way to read faster?": "I read a chapter of my novel before bed.",
    "What does a plumber charge?": "The plumber, Mr. Henderson, said the leak under the bathroom sink needs a new valve",
    "Let's play a game.": "We played cards after dinner", "What is a good game to play with kids?": "We played cards after dinner",
    "What's the best way to fall asleep?": "What's a good way to fall asleep faster?"}

def build(gguf):
    rows = []
    for u, a in seed.PAIRS + EXTRA: rows += [("user", u), ("assistant", a)]
    rows = [(i + 1, r, t) for i, (r, t) in enumerate(rows)]
    db = sqlite3.connect(":memory:")
    db.execute("CREATE VIRTUAL TABLE search USING fts5(text, ref UNINDEXED, tokenize='porter unicode61')")
    for s, _, t in rows: db.execute("INSERT INTO search(text, ref) VALUES (?, ?)", (t, str(s)))
    # sentences for rule 4: clauses split at sentence ends, commas and "and"/"but"
    pieces = []
    for s, _, t in rows:
        for part in re.split(r"(?<=[.!?,;])\s+|\s+(?:and|but|while)\s+", t):
            if len(part.split()) >= 1 and part.strip(): pieces.append((s, part.strip()))
    queries = [q for q, _, _ in POS] + UNREL
    vecs = embed(gguf, [t for _, _, t in rows] + [p for _, p in pieces] + [QP + q for q in queries])
    n, m = len(rows), len(pieces)
    return rows, db, pieces, vecs[:n], vecs[n:n + m], vecs[n + m:], queries

_pieces_cache = {}
def wordpieces(gguf, w):
    if w not in _pieces_cache:
        out = subprocess.run(["llama-tokenize", "-m", gguf, "-p", w, "--no-bos", "--no-parse-special", "--ids"], capture_output=True, text=True).stdout
        _pieces_cache[w] = len(json.loads(out[out.index("["):]))
    return _pieces_cache[w]

def main(gguf, dst):
    rows, db, pieces, rv, pv, qv, queries = build(gguf)
    N = len(rows)
    dot = lambda a, b: sum(x * y for x, y in zip(a, b))
    npos = len(POS)
    def target_rows(word):
        s = next(s for s, r, t in rows if r == "user" and word in t.lower())
        return {s, s + 1}
    # per query, per row features
    feats = []
    for qi, q in enumerate(queries):
        ts = terms(q)
        sets = {t: {int(r[0]) for r in db.execute("SELECT ref FROM search WHERE search MATCH ?", ('"%s"' % t,))} for t in ts}
        sets_prefix = {t: {int(r[0]) for r in db.execute("SELECT ref FROM search WHERE search MATCH ?", ('"%s"*' % t,))} for t in ts}
        cos = [dot(qv[qi], v) for v in rv]
        mean, sd = statistics.mean(cos), statistics.pstdev(cos)
        sent = {}
        for (s, _), v in zip(pieces, pv): sent[s] = max(sent.get(s, -1), dot(qv[qi], v))
        idf = {t: math.log((N - len(sets[t]) + .5) / (len(sets[t]) + .5)) for t in ts if sets[t]}
        per = {}
        for s, _, _ in rows:
            matched = [t for t in ts if s in sets[t]]
            bm = None
            f = {"cos": cos[s - 1], "z": (cos[s - 1] - mean) / sd if sd else 0, "sent": sent.get(s, -1),
                 "idfmax": max((idf[t] for t in matched), default=0.0), "idfmean": statistics.mean([idf[t] for t in matched]) if matched else 0.0,
                 "multi": any(wordpieces(gguf, t) >= 2 for t in matched)}
            per[s] = f
        feats.append(per)
    # BM25 per-term for the baseline
    def bm25(q):
        ts = terms(q)
        if not ts: return {}
        ms = ['"%s"*' % t if i == len(ts) - 1 else '"%s"' % t for i, t in enumerate(ts)]
        sets = [{int(r[0]) for r in db.execute("SELECT ref FROM search WHERE search MATCH ?", (x,))} for x in ms]
        return {int(r): -k / sum(int(r) in x for x in sets) for r, k in db.execute("SELECT ref, bm25(search) FROM search WHERE search MATCH ?", (" OR ".join(ms),))}
    for qi, q in enumerate(queries):
        b = bm25(q)
        for s in feats[qi]: feats[qi][s]["bm25"] = b.get(s, 0.0)

    # a rule maps (features of a row, params) -> bool; params are fitted
    def best(qi, key, rows_):   # best score of a query on the given rows
        return max(feats[qi][s][key] for s in rows_)
    def fit(pos, neg):   # the smallest cut that lets no unrelated utterance through, and how many positives it keeps
        cut = max(neg) + 1e-9
        return cut, sum(p >= cut for p in pos)
    out = {"saved": N, "positives": npos, "unrelatedAsked": len(UNREL), "relabelled": [], "modes": {}}
    txt = {s: t for s, _, t in rows}
    neg_ids = [j for j, q in enumerate(UNREL) if q not in RELABEL]
    out["unrelated"] = len(neg_ids)
    out["relabelled"] = [{"query": q, "about": RELABEL[q]} for q in UNREL if q in RELABEL]
    for mode in ("all rows", "user rows only"):
        allrows = [s for s, r, _ in rows if mode == "all rows" or r == "user"]
        tgt = [{s for s in target_rows(w) if s in allrows} for _, _, w in POS]
        res = []
        def best(qi, key, rs): return max(feats[qi][s][key] for s in rs)
        def score_vec(key):
            return [best(i, key, tgt[i]) for i in range(npos)], [best(npos + j, key, allrows) for j in neg_ids]
        def add(name, pp, nn, note=""):
            e = {"rule": name, "positives": f"{sum(pp)}/{npos}", "unrelatedAccepted": f"{sum(nn)}/{len(neg_ids)}",
                 "acceptedUnrelated": [UNREL[neg_ids[j]] for j, x in enumerate(nn) if x], "missedPositives": [POS[i][0] for i, x in enumerate(pp) if not x], "note": note}
            res.append(e); return e
        def heldout(pos, neg):
            r = []
            for _ in range(30):
                ip, ineg = list(range(len(pos))), list(range(len(neg)))
                rng.shuffle(ip); rng.shuffle(ineg)
                hp, hn = len(pos) // 2, len(neg) // 2
                cut = max(neg[i] for i in ineg[:hn]) + 1e-9
                r.append((sum(pos[i] >= cut for i in ip[hp:]) / len(ip[hp:]), sum(neg[i] >= cut for i in ineg[hn:]) / len(ineg[hn:])))
            return round(statistics.mean(x[0] for x in r), 3), round(statistics.mean(x[1] for x in r), 3)
        rng = random.Random(7)
        ct, tt = 0.596, 3.064
        any_ = lambda f: ([any(f(i, s) for s in tgt[i]) for i in range(npos)], [any(f(npos + j, s) for s in allrows) for j in neg_ids])
        add("0 baseline (in the app): cosine>=0.596 or text>=3.064", *any_(lambda q, s: feats[q][s]["cos"] >= ct or feats[q][s]["bm25"] >= tt))
        add("0a cosine>=0.596 alone", *any_(lambda q, s: feats[q][s]["cos"] >= ct))
        p1, n1 = any_(lambda q, s: feats[q][s]["multi"])
        add("1 text by term kind: a matched query term is several word pieces", p1, n1, "no cut")
        fitted = {}
        for name, key in [("2a text idf (max matched term), no length", "idfmax"), ("2b text idf (mean of matched terms), no length", "idfmean"),
                          ("3a cosine z-score (above the query's mean in spreads)", "z"), ("4 cosine against the best matched clause", "sent"), ("0b cosine, refitted", "cos")]:
            pos, neg = score_vec(key)
            cut, kept = fit(pos, neg)
            ho = heldout(pos, neg)
            add(f"{name}, cut {cut:.3f}", [p >= cut for p in pos], [n >= cut for n in neg], f"held-out halves: positives {ho[0]}, unrelated accepted {ho[1]}")
            fitted[key] = ([p >= cut for p in pos], [n >= cut for n in neg])
        bestc = None
        zs = sorted({round(feats[i][s]["z"], 2) for i in range(npos) for s in tgt[i]})
        acs = sorted({round(feats[i][s]["cos"], 3) for i in range(npos) for s in tgt[i]})
        for zc in zs[::3]:
            for ac in acs[::2]:
                ok = lambda q, s: feats[q][s]["z"] >= zc and feats[q][s]["cos"] >= ac
                if any(any(ok(npos + j, s) for s in allrows) for j in neg_ids): continue
                kept = sum(any(ok(i, s) for s in tgt[i]) for i in range(npos))
                if bestc is None or kept > bestc[0]: bestc = (kept, zc, ac)
        if bestc:
            _, zc, ac = bestc
            add(f"3b cosine z>={zc} AND cosine>={ac} (grid, in-sample)", *any_(lambda q, s: feats[q][s]["z"] >= zc and feats[q][s]["cos"] >= ac))
        texts = {"1 kind": (p1, n1), "2a idf max": fitted["idfmax"], "2b idf mean": fitted["idfmean"]}
        coss = {"cosine": fitted["cos"], "z": fitted["z"], "clause": fitted["sent"]}
        for tn, (tp, tn_) in texts.items():
            for cn, (cp, cn_) in coss.items():
                add(f"5 union: text {tn} OR cosine {cn}", [a or b for a, b in zip(tp, cp)], [a or b for a, b in zip(tn_, cn_)], "each side fitted to let no unrelated through alone")
        # union with the in-app absolute cosine cut replaced by the best zero-unrelated pair is the table above; also the plain union
        out["modes"][mode] = res
        # which saved rows let the baseline's unrelated accepts through (for relabelling)
        out.setdefault("baselinePairs", {})[mode] = [
            {"query": UNREL[j], "row": txt[max(allrows, key=lambda s: feats[npos + j][s]["cos"])][:70], "cos": round(max(feats[npos + j][s]["cos"] for s in allrows), 3)}
            for j in range(len(UNREL)) if any(feats[npos + j][s]["cos"] >= ct for s in allrows)]
    json.dump(out, open(dst, "w"), indent=1)
    for mode, res in out["modes"].items():
        print("==", mode)
        for e in res: print(f'{e["rule"][:78]:78s} pos {e["positives"]:6s} unrel {e["unrelatedAccepted"]:6s} {e["note"][:60]}')
    return out, feats, rows

if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
