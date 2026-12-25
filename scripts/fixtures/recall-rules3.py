#!/usr/bin/env python3
"""Third measurement round for the recall gate (context plan 4.10, decision 14): how the gate behaves as the timeline grows.

  recall-rules3.py <bge-small gguf> <results json> [cache dir]

The saved set is the 92 rows of recall-rules.py (46 exchanges, the same 61 positives and 69 unrelated queries, the same 22
relabelled), padded to N = 92 ... 40,000 rows with seeded, varied everyday companion turns (user and reply rows) that share no
term with any positive query. Rows are nested: the rows of N = 400 are the rows of N = 92 and the first 308 filler rows.
Rule choice was made on this one set; held-out splits (recall-rules.py, recall-rules2.py) re-fit only the cut.

Reproducible from committed files: the fit for the 92 calibration rows and 152 queries reads their vectors from
docs/ai/evidence/T03/phone-embeddings.json (RECALL_PHONE_DUMP, the phone's own, from the harness `embed_dump`) or computes the Mac's with the GGUF;
the filler rows are regenerated from the committed texts (recall-filler2.py and the templates here, seeded) and embedded with `llama-embedding` and
the same GGUF (cached in the cache directory), so no filler vector is committed. The cost figures here are NumPy on the Mac; the Swift figures are
`hub-cost-sim.json` (simulator) and the phone's (`validation/t03.sh`, harness `hub_cost`).
"""
import sys
sys.dont_write_bytecode = True
import importlib.util, json, math, pathlib, random, re, statistics, subprocess, time
import numpy as np
from statistics import NormalDist

HERE = pathlib.Path(__file__).resolve().parent
src = open(HERE / "recall-rules.py").read().replace('if __name__ == "__main__":\n    main(sys.argv[1], sys.argv[2])', "")
ns = {"__file__": str(HERE / "recall-rules.py"), "__name__": "rules"}
exec(compile(src, "rules", "exec"), ns)
POS, UNREL, RELABEL, build, terms, wordpieces, QP = (ns[k] for k in ("POS", "UNREL", "RELABEL", "build", "terms", "wordpieces", "QP"))
if len(sys.argv) > 1 and sys.argv[1] == "dump-args":   # the arguments of the harness command `embed_dump`: the calibration rows and queries
    print(json.dumps({"rows": [t for u, a in ns["seed"].PAIRS + ns["EXTRA"] for t in (u, a)], "queries": [q for q, _, _ in POS] + UNREL}))
    sys.exit(0)
NS = [92, 400, 1_000, 4_000, 10_000, 40_000]

# ---- filler: everyday companion talk, seeded --------------------------------------------------------------------------
USER_T = ["I {did} {obj} {when}.", "{when_c} I {did} {obj} and {felt}.", "I'm {plan} {obj} {when}.", "Do you think {obj} is {adj}?", "My {rel} {did2} {obj} {when}.",
          "I can't decide whether to {act} {obj} or {act} {obj2}.", "It's {adj} {when}, so I {did} {obj}.", "I've been {ing} {obj} a lot lately.",
          "{when_c} my {rel} and I {did} {obj}.", "Should I {act} {obj} {when}?", "I {felt2} about {obj} {when}.", "We {did} {obj} and then {did} {obj2}."]
USER_S = dict(
    did=["bought", "tried", "finished", "lost", "found", "ordered", "fixed", "cleaned", "borrowed", "sold", "painted", "packed", "cooked", "carried", "wrapped"],
    did2=["bought", "tried", "finished", "lost", "found", "ordered", "fixed", "cleaned", "borrowed", "sold", "painted", "packed"],
    obj=["a new lamp", "the old sofa", "some oranges", "a pair of boots", "the garden hose", "a heavy suitcase", "two tickets", "a jar of honey", "the broken chair",
         "a stack of magazines", "the spare key", "a tiny telescope", "some paint", "a woollen scarf", "the front door", "a wooden shelf", "a bag of rice", "the bike tyre",
         "a pot of tea", "the extension cord", "some candles", "a folding table", "the window blinds", "a basket of laundry", "the coffee grinder", "a pack of cards"],
    obj2=["the blue curtains", "a cheap umbrella", "some carrots", "the yoga mat", "a tin of biscuits", "the toolbox", "a roll of tape", "the kettle", "a sewing kit", "the ladder"],
    when=["this morning", "yesterday", "last night", "on Monday", "after breakfast", "before lunch", "this evening", "over the weekend", "earlier today", "last week",
          "on Thursday", "a few days ago", "just now", "this afternoon"],
    when_c=["This morning", "Yesterday", "Last night", "On Monday", "After breakfast", "Before lunch", "This evening", "Over the weekend", "Earlier today", "Last week"],
    felt=["felt pleased", "felt a bit silly", "got a little tired", "was in a good mood", "wanted a nap", "felt quite proud", "got distracted"],
    felt2=["feel unsure", "feel hopeful", "feel a bit nervous", "feel curious", "feel relaxed", "feel puzzled", "feel rushed"],
    plan=["planning to get", "thinking of buying", "hoping to fix", "going to clean", "about to try", "planning to sort", "aiming to finish"],
    adj=["cheap", "lovely", "noisy", "heavy", "pretty useful", "overrated", "surprisingly good", "a bit too big", "really practical", "rather dull"],
    rel=["brother", "friend", "colleague", "uncle", "roommate", "aunt", "teammate", "classmate", "landlady"],
    act=["buy", "keep", "return", "borrow", "repair", "swap", "donate", "store", "wash"],
    ing=["thinking about", "shopping for", "reading about", "looking at", "talking about", "saving up for", "dreaming of"])
REPLY_T = ["{ack} {tail}", "{ack} Tell me more about {topic}.", "{tail} {ack2}", "That {sounds}. {tail}", "{ack} {tip}", "{tip} {ack2}"]
REPLY_S = dict(
    ack=["I see.", "That makes sense.", "Interesting.", "Good to know.", "Got it.", "Fair enough.", "I understand.", "Thanks for telling me.", "Right."],
    ack2=["Let me know how it goes.", "I hope it works out.", "Keep me posted.", "Sounds like a plan.", "Take your time.", "I'm here if you need me."],
    tail=["It sounds like a busy stretch.", "That is a fairly common thing to run into.", "Small decisions add up over a week.", "Most people feel the same about it.",
          "There is no rush with that.", "It often helps to sleep on it.", "A short list can make it easier.", "It is worth taking a moment to enjoy it."],
    sounds=["sounds reasonable", "sounds like fun", "sounds tiring", "sounds practical", "sounds like a good idea", "sounds a little stressful", "sounds familiar"],
    topic=["that", "how it went", "your plans", "the details", "how you felt", "what happened next", "why it matters to you"],
    tip=["Writing it down can help.", "Maybe ask someone you trust.", "Try doing the easy part first.", "A short walk might clear your head.", "Compare a couple of options.",
         "Set a small deadline for it.", "Check it again tomorrow with fresh eyes."])
def fill(t, S, rng):
    return re.sub(r"\{(\w+)\}", lambda m: rng.choice(S[m.group(1)]), t)
def make_filler(count, banned):
    rng, out, seen = random.Random(2026), [], set()
    while len(out) < count:
        for t, S in ((rng.choice(USER_T), USER_S), (rng.choice(REPLY_T), REPLY_S)):
            text = fill(t, S, rng)
            if text in seen or set(terms(text)) & banned: continue
            seen.add(text); out.append(("user" if S is USER_S else "assistant", text))
            if len(out) == count: break
    return out

def embed_cached(gguf, texts, path):
    path = pathlib.Path(path)
    if path.exists(): return np.load(path)
    sep, out = "<#s#>", []
    for i in range(0, len(texts), 3000):
        r = subprocess.run(["llama-embedding", "-m", gguf, "--pooling", "cls", "--embd-normalize", "2", "--embd-output-format", "array", "--embd-separator", sep,
                            "-p", sep.join(texts[i:i + 3000]), "-ngl", "0"], capture_output=True, text=True)
        out += json.loads(r.stdout[r.stdout.index("[["):])
    a = np.array(out, dtype=np.float32); np.save(path, a); return a

def clean(o):
    """NaN and infinities (a gap that does not exist) become null: strict JSON parsers reject them."""
    if isinstance(o, dict): return {k: clean(v) for k, v in o.items()}
    if isinstance(o, (list, tuple)): return [clean(v) for v in o]
    if hasattr(o, "item"): o = o.item()
    return None if isinstance(o, float) and not math.isfinite(o) else o

def main(gguf, dst, cache):
    cache = pathlib.Path(cache); cache.mkdir(parents=True, exist_ok=True)
    rows, db_base, pieces, rv, pv, qv, queries = build(gguf)
    nbase, npos = len(rows), len(POS)
    # A dump of the phone's own embeddings (harness `embed_dump`) replaces the calibration rows' and queries' vectors; the filler stays the Mac's.
    import os
    if os.environ.get("RECALL_PHONE_DUMP"):
        dump = json.load(open(os.environ["RECALL_PHONE_DUMP"])); dump = dump.get("result", dump)
        rv = [dump["rows"][t] for _, _, t in rows]; qv = [dump["queries"][q] for q in queries]
        extm_phone = True
    else:
        extm_phone = False
    banned = {t for q, _, w in POS for t in terms(q) + [w]}
    filler = make_filler(NS[-1] - nbase, banned)
    texts = [t for _, t in filler]
    fv = embed_cached(gguf, texts, cache / "filler.npy")
    Rall = np.vstack([np.array(rv, dtype=np.float32), fv]).astype(np.float64)
    Q = np.array(qv, dtype=np.float64)
    roles = [r for _, r, _ in rows] + [r for r, _ in filler]
    alltext = [t for _, _, t in rows] + texts
    nq = len(queries)
    tgt = []
    for _, _, w in POS:
        s = next(s for s, r, t in rows if r == "user" and w in t.lower()); tgt.append([s - 1, s])
    neg_ids = [j for j, q in enumerate(UNREL) if q not in RELABEL]; rel_ids = [j for j, q in enumerate(UNREL) if q in RELABEL]
    # ---- the term-kind rule over the whole filled timeline (one FTS index; rows of smaller N are a prefix) -------------------
    import sqlite3
    db = sqlite3.connect(":memory:")
    db.execute("CREATE VIRTUAL TABLE search USING fts5(text, ref UNINDEXED, tokenize='porter unicode61')")
    db.executemany("INSERT INTO search(text, ref) VALUES (?, ?)", [(t, str(i)) for i, t in enumerate(alltext)])
    multi_exact = np.zeros((nq, len(alltext)), bool); multi_prefix = np.zeros((nq, len(alltext)), bool)
    for qi, q in enumerate(queries):
        ts = terms(q)
        for ti, t in enumerate(ts):
            if wordpieces(gguf, t) < 2: continue
            for (ref,) in db.execute("SELECT ref FROM search WHERE search MATCH ?", ('"%s"' % t,)): multi_exact[qi, int(ref)] = True
            m = '"%s"*' % t if ti == len(ts) - 1 else '"%s"' % t   # plan 4.9: prefix match on the last term
            for (ref,) in db.execute("SELECT ref FROM search WHERE search MATCH ?", (m,)): multi_prefix[qi, int(ref)] = True
    results = {"saved": nbase, "Ns": NS, "queries": {"positives": npos, "unrelated": len(neg_ids), "relabelled": len(rel_ids)}, "variantsCompared": 0, "perN": {}}

    def hub_stats(R, N, k_mode):
        kk = N - 1 if k_mode == "all" else max(1, math.ceil(math.sqrt(N)))
        kk = max(1, min(kk, N - 1)) if N > 1 else 0
        if N < 2: return None, None, 0
        if k_mode == "all":
            rr = (R @ R.sum(axis=0) - np.einsum("ij,ij->i", R, R)) / (N - 1)
        else:
            rr = np.empty(N)
            R32 = R.astype(np.float32)
            for b in range(0, N, 1000):
                S = R32[b:b + 1000] @ R32.T
                S[np.arange(S.shape[0]), np.arange(b, b + S.shape[0])] = -np.inf   # a row's hub mean excludes the row itself
                rr[b:b + 1000] = np.partition(S, -kk, axis=1)[:, -kk:].mean(axis=1)
        return rr, kk, kk

    def csls(R, N, k_mode):
        C = Q @ R.T
        rr, kk, _ = hub_stats(R, N, k_mode)
        rq = C.mean(axis=1) if k_mode == "all" else np.partition(C, -kk, axis=1)[:, -kk:].mean(axis=1)
        return 2 * C - rq[:, None] - rr[None, :], C

    def stats_for(S, N, tgt_n, kk):
        sd = S.std(axis=1); sd = np.where(sd == 0, np.inf, sd)
        Z = (S - S.mean(axis=1, keepdims=True)) / sd[:, None]
        top = -np.sort(-np.partition(S, -(kk + 1), axis=1)[:, -(kk + 1):], axis=1) if N > kk + 1 else -np.sort(-S, axis=1)
        a = S.argmax(axis=1)
        g1 = np.full(S.shape[0], -np.inf); g2 = np.full(S.shape[0], -np.inf)
        out = {"z": [], "g1": [], "g2": []}
        def per_query(qi, rs):
            z = max(Z[qi, r] for r in rs)
            def g1_(r): return (top[qi, 0] - top[qi, 1]) / sd[qi] if r == a[qi] else (S[qi, r] - top[qi, 0]) / sd[qi]
            def g2_(r):
                if r == a[qi]: return (top[qi, 0] - top[qi, 1:kk + 1].mean()) / sd[qi]
                inc = [v for v in top[qi, :kk + 1] if v != S[qi, r]][:kk]
                return (S[qi, r] - np.mean(inc)) / sd[qi]
            return z, max(g1_(r) for r in rs), max(g2_(r) for r in rs)
        for qi in range(npos): 
            z, x, y = per_query(qi, tgt_n[qi]); out["z"].append(z); out["g1"].append(x); out["g2"].append(y)
        for j in range(len(UNREL)):
            qi = npos + j
            out["z"].append(Z[qi].max()); out["g1"].append((top[qi, 0] - top[qi, 1]) / sd[qi]); out["g2"].append((top[qi, 0] - top[qi, 1:kk + 1].mean()) / sd[qi])
        return {k: np.array(v) for k, v in out.items()}

    per = {}
    for N in NS:
        R = Rall[:N]
        entry = {}
        for k_mode in ("sqrtN", "all"):
            S, C = csls(R, N, k_mode)
            kk = max(1, math.ceil(math.sqrt(N)))
            entry[k_mode] = stats_for(S, N, tgt, kk)
        entry["kind_exact"] = multi_exact[:, :N]; entry["kind_prefix"] = multi_prefix[:, :N]
        per[N] = entry
        print("N", N, "done", flush=True)

    def kind_vec(N, which):
        m = per[N]["kind_" + which]
        return m[:npos].any(axis=1) if False else None
    def kind_pass_pos(N, which): return [bool(per[N]["kind_" + which][i, tgt[i]].any()) for i in range(npos)]
    def kind_hit_unrel(N, which, ids): return [bool(per[N]["kind_" + which][npos + j].any()) for j in ids]

    def split(v): return v[:npos], v[npos:]
    def count_at(N, k_mode, stat, cut, which="exact"):
        pos, unr = split(per[N][k_mode][stat]); kp = kind_pass_pos(N, which)
        pp = [kp[i] or pos[i] >= cut for i in range(npos)]
        ku = kind_hit_unrel(N, which, range(len(UNREL)))
        un = [ku[j] or unr[j] >= cut for j in range(len(UNREL))]
        return sum(pp), sum(un[j] for j in neg_ids), sum(un[j] for j in rel_ids)
    def refit(N, k_mode, stat):
        pos, unr = split(per[N][k_mode][stat]); cut = max(unr[j] for j in neg_ids) + 1e-9
        return cut, count_at(N, k_mode, stat, cut)[0]

    # ---- A: the headline rule with the N = 92 cut ---------------------------------------------------------------------------
    cut92, _ = refit(92, "sqrtN", "z")
    A = []
    for N in NS:
        pos, unr = split(per[N]["sqrtN"]["z"])
        p, n, r = count_at(N, "sqrtN", "z", cut92)
        cn, pn = refit(N, "sqrtN", "z")
        ku = kind_hit_unrel(N, "exact", neg_ids)
        A.append({"N": N, "cut": round(cut92, 3), "positives": f"{p}/{npos}", "unrelatedAccepted": f"{n}/{len(neg_ids)}", "relabelledAccepted": f"{r}/{len(rel_ids)}",
                  "maxUnrelatedZ": round(float(max(unr[j] for j in neg_ids)), 3), "refitCut": round(float(cn), 3), "positivesAtRefit": f"{pn}/{npos}", "kindOnlyFalseAccepts": sum(ku)})
    results["A_headline"] = {"statistic": "z of CSLS (k = ceil(sqrt N)), statistics over all rows, union term kind", "cutFittedAt92": round(cut92, 4), "table": A}
    # ---- A: statistics that need no cut depending on N -----------------------------------------------------------------------
    cands = {}
    def stable_const(k_mode, stat, transform):
        # the smallest constant that lets no unrelated through at any N: the largest value of transform(max unrelated stat, N)
        return max(transform(max(split(per[N][k_mode][stat])[1][j] for j in neg_ids), N) for N in NS) + 1e-9
    nd = NormalDist()
    def Phi_inv(p): return nd.inv_cdf(min(1 - 1e-16, max(1e-16, p)))
    forms = {
        "(i) z >= c*sqrt(2 ln N)": (lambda v, N: v / math.sqrt(2 * math.log(N)), lambda c, N: c * math.sqrt(2 * math.log(N)), "z"),
        "(iii) z >= PhiInv(1 - alpha/N), alpha = expected chance rows": (lambda v, N: N * (1 - nd.cdf(v)), None, "z"),
        "(ii-a) gap: best minus second, in spreads": (lambda v, N: v, lambda c, N: c, "g1"),
        "(ii-b) gap: best minus mean of next ceil(sqrt N), in spreads": (lambda v, N: v, lambda c, N: c, "g2"),
    }
    table = {}
    for k_mode in ("sqrtN", "all"):
        for name, (tr, cutf, stat) in forms.items():
            results["variantsCompared"] += 2
            if name.startswith("(iii)"):
                a92 = 92 * (1 - nd.cdf(cut92))
                a_stable = min(N * (1 - nd.cdf(max(split(per[N][k_mode]["z"])[1][j] for j in neg_ids))) for N in NS) * (1 - 1e-9)
                fixed = lambda N, a=a92: Phi_inv(1 - a / N)
                stab = lambda N, a=a_stable: Phi_inv(1 - a / N)
                params = {"alphaFittedAt92": a92, "alphaStable": a_stable}
            else:
                c92 = (max(split(per[92][k_mode][stat])[1][j] for j in neg_ids) + 1e-9)
                c92 = tr(c92, 92); cs = stable_const(k_mode, stat, tr)
                fixed = lambda N, c=c92: cutf(c, N); stab = lambda N, c=cs: cutf(c, N)
                params = {"cFittedAt92": c92, "cStable": cs}
            rows_ = []
            for N in NS:
                p92 = count_at(N, k_mode, stat, fixed(N)); ps = count_at(N, k_mode, stat, stab(N))
                rows_.append({"N": N, "cutFitted92": round(fixed(N), 3), "positives92": p92[0], "unrelated92": p92[1], "cutStable": round(stab(N), 3), "positivesStable": ps[0], "unrelatedStable": ps[1]})
            table[f"{k_mode} | {name}"] = {"params": params, "perN": rows_}
    results["A_statistics"] = table
    # ---- D: the term-kind rule on its own, exact against prefix matching -----------------------------------------------------
    D = []
    for N in NS:
        d = {"N": N}
        for which in ("exact", "prefix"):
            kp = kind_pass_pos(N, which)
            d[which] = {"positives": sum(kp), "unrelatedAccepted": sum(kind_hit_unrel(N, which, neg_ids)), "relabelledAccepted": sum(kind_hit_unrel(N, which, rel_ids)),
                        "acceptedUnrelated": [UNREL[j] for j in neg_ids if per[N]["kind_" + which][npos + j].any()][:8]}
        D.append(d)
    results["D_termKind"] = D
    # ---- B: k = all rows against ceil(sqrt N), headline statistic with its own N = 92 cut ---------------------------------------
    B = []
    for N in NS:
        e = {"N": N}
        for k_mode in ("sqrtN", "all"):
            c92k, _ = refit(92, k_mode, "z")
            p, n, r = count_at(N, k_mode, "z", c92k); cn, pn = refit(N, k_mode, "z")
            e[k_mode] = {"cut92": round(c92k, 3), "positives": p, "unrelated": n, "refitCut": round(float(cn), 3), "positivesAtRefit": pn}
        B.append(e)
    results["B_kAllVsSqrt"] = B
    # ---- C: undefined cases -----------------------------------------------------------------------------------------------------
    C_ = {"maxPossibleZ": "sqrt(N - 1) for the population spread, so a cut c can pass nothing below N = 1 + c^2", "smallestNForCut92": math.ceil(1 + cut92 ** 2)}
    small = {}
    for N in (1, 2, 3, 5, 25, 92):
        R = Rall[:N]
        if N < 2: small[N] = {"hub": "undefined (no other row)", "spread": "undefined"}; continue
        S, _ = csls(R, N, "all")
        sd = S.std(axis=1)
        Z = np.where(sd[:, None] > 0, (S - S.mean(axis=1, keepdims=True)) / np.where(sd == 0, 1, sd)[:, None], 0)
        small[N] = {"maxZOverQueries": round(float(Z.max()), 3), "queriesWithZeroSpread": int((sd == 0).sum()), "bound": round(math.sqrt(N - 1), 3), "passAtCut92": int((Z.max(axis=1) >= cut92).sum())}
    ident = np.tile(Rall[:1], (5, 1)); Si, _ = csls(ident, 5, "all")
    small["5 identical rows"] = {"spreadZeroForAllQueries": bool((Si.std(axis=1) < 1e-12).all())}
    # a row's hub mean with and without the row itself, at N = 92
    R = Rall[:92]; sims = R @ R.T; kk = 10
    inc = np.sort(sims, axis=1)[:, -kk:].mean(axis=1); exc = (np.sort(sims, axis=1)[:, -(kk + 1):-1]).mean(axis=1)
    small["hubWithSelf_vs_without_meanDifference"] = round(float((inc - exc).mean()), 4)
    C_["small"] = small; results["C_undefined"] = C_
    # ---- E: margin at the chosen statistic is computed by the caller from A_statistics; raw numbers here -------------------------
    E = {}
    for N in (92, 4_000):
        pos, unr = split(per[N]["all"]["z"]); kp = kind_pass_pos(N, "exact")
        zonly = sorted(pos[i] for i in range(npos) if not kp[i])
        E[N] = {"highestUnrelatedZ": round(float(max(unr[j] for j in neg_ids)), 3), "lowestPositiveZ": round(float(min(pos)), 3), "positivesNotRescuedByKindSortedLow": [round(float(x), 3) for x in zonly[:6]]}
    results["E_margin_allRows"] = E
    G = {}
    for N in NS:
        pos, unr = split(per[N]["all"]["g1"]); kp = kind_pass_pos(N, "exact"); hi = max(unr[j] for j in neg_ids)
        accepted = sorted(pos[i] for i in range(npos) if pos[i] >= hi and not kp[i])
        G[N] = {"highestUnrelatedGap": round(float(hi), 3), "lowestAcceptedPositiveGap": round(float(accepted[0]), 3) if accepted else None,
                "marginInSpreads": round(float(accepted[0] - hi), 3) if accepted else None, "positivesAcceptedByGapAlone": len(accepted)}
    results["E_margin_gapAllRows"] = G

    # ---- G: the chosen rule (gap statistic, k = all rows excluding self, cut, union term kind) ---------------------------------
    CUT = results["A_statistics"]["all | (ii-a) gap: best minus second, in spreads"]["params"]["cStable"]
    def category(q, kind, word):
        tw = next(t for s_, r, t in rows if r == "user" and word in t.lower()); long = len(tw.split()) > 20
        if kind == "paraphrase": return "paraphrase"
        words = q.rstrip("?").split()
        if any(c.isdigit() for c in q) and len(words) <= 3: return "number alone"
        if len(words) == 1 or (len(words) == 2 and "?" not in q and not q.lower().startswith(("what", "who", "where", "when"))): return "name or word alone" + (" (long turn)" if long else "")
        return "name inside a question" + (" (long turn)" if long else "")
    cats = [category(q, k, w) for q, k, w in POS]
    G = {"cut": round(float(CUT), 4)}
    rng = random.Random(7)
    for N in (92, 4_000):
        g = per[N]["all"]["g1"]; pos, unr = g[:npos], g[npos:]
        kp = kind_pass_pos(N, "exact"); ku = kind_hit_unrel(N, "exact", range(len(UNREL)))
        passp = [kp[i] or pos[i] >= CUT for i in range(npos)]
        passu = [ku[j] or unr[j] >= CUT for j in range(len(UNREL))]
        kinds = {}
        for c, ok in zip(cats, passp):
            d = kinds.setdefault(c, {"found": 0, "missed": 0}); d["found" if ok else "missed"] += 1
        hp, hn = [], []
        for _ in range(30):
            ip, ineg = list(range(npos)), neg_ids[:]
            rng.shuffle(ip); rng.shuffle(ineg)
            cut = max(unr[j] for j in ineg[:len(ineg) // 2]) + 1e-9
            test_p, test_n = ip[npos // 2:], ineg[len(ineg) // 2:]
            hp.append(sum(kp[i] or pos[i] >= cut for i in test_p) / len(test_p)); hn.append(sum(ku[j] or unr[j] >= cut for j in test_n) / len(test_n))
        scut = max(unr) + 1e-9
        sp = sum(kp[i] or pos[i] >= scut for i in range(npos))
        G[str(N)] = {"positivesFound": sum(passp), "positives": npos, "byKind": kinds, "unrelatedAccepted": sum(passu[j] for j in neg_ids),
                     "heldOutPositivesFraction": round(statistics.mean(hp), 3), "heldOutUnrelatedAcceptedFraction": round(statistics.mean(hn), 3),
                     "relabelledPassing": sum(passu[j] for j in rel_ids), "relabelled": len(rel_ids),
                     "strict": {"unrelatedAtCut": sum(passu), "unrelatedTotal": len(UNREL), "refitCut": round(float(scut), 4), "positivesAtRefit": int(sp),
                                "unrelatedAcceptedAtRefit": sum(ku)}}
    # the statistic on the first rows of the calibration timeline
    tiny = {}
    for N in (2, 3, 5, 24):
        S, _ = csls(Rall[:N], N, "all")
        sd = S.std(axis=1); order = np.sort(S, axis=1)[:, ::-1]; a = S.argmax(axis=1)
        gap = np.where(sd > 0, (order[:, 0] - order[:, 1]) / np.where(sd == 0, 1, sd), 0.0)
        present = [i for i in range(npos) if all(r < N for r in tgt[i]) or any(r < N for r in tgt[i])]
        def pos_gap(i):
            rs = [r for r in tgt[i] if r < N]
            return max(gap[i] if r == a[i] else (S[i, r] - order[i, 0]) / sd[i] for r in rs)
        pp = [i for i in present if multi_exact[i, [r for r in tgt[i] if r < N]].any() or pos_gap(i) >= CUT]
        uu = [j for j in neg_ids if multi_exact[npos + j, :N].any() or gap[npos + j] >= CUT]
        tiny[str(N)] = {"definedForAllQueries": bool((sd > 0).all()), "maxGap": round(float(gap.max()), 3), "positivesWithRowPresent": len(present), "positivesAccepted": len(pp), "unrelatedAccepted": len(uu)}
    G["firstRows"] = tiny
    # sums rebuilt from scratch
    rebuild = {}
    import sqlite3 as _sq
    for n in (4_000, 40_000):
        M = Rall[:n].astype(np.float32)
        t = time.perf_counter(); tot = M.sum(axis=0, dtype=np.float64); sums = (M @ tot.astype(np.float32) - 1.0) / (n - 1); compute = (time.perf_counter() - t) * 1000
        con = _sq.connect(":memory:"); con.execute("CREATE TABLE v(id INTEGER PRIMARY KEY, vec BLOB)")
        con.executemany("INSERT INTO v VALUES (?, ?)", [(i, M[i].tobytes()) for i in range(n)])
        t = time.perf_counter(); got = np.frombuffer(b"".join(r[0] for r in con.execute("SELECT vec FROM v")), dtype=np.float32).reshape(n, -1); read = (time.perf_counter() - t) * 1000
        rebuild[str(n)] = {"computeSumsMs": round(compute, 2), "readVectorsFromSQLiteMs": round(read, 1)}
    G["sumsRebuildFromScratch"] = rebuild
    results["G_chosenRule"] = G
    ext = importlib.util.spec_from_file_location("ext", HERE / "recall-rules3-ext.py"); extm = importlib.util.module_from_spec(ext); ext.loader.exec_module(extm)
    f2 = importlib.util.spec_from_file_location("f2", HERE / "recall-filler2.py"); f2m = importlib.util.module_from_spec(f2); f2.loader.exec_module(f2m)
    extm.PHONE = extm_phone
    extm.run(gguf, cache, results, Rall[:nbase], alltext[:nbase], Q, queries, POS, UNREL, RELABEL, tgt, neg_ids, Rall[nbase:], alltext[nbase:], terms, wordpieces,
             embed_cached, banned, CUT, f2m, NS)

    # ---- F: cost of the design as written: one running vector sum updated in the row's transaction ---------------------------------------
    hub_cost = pathlib.Path(__file__).resolve().parents[2] / "docs/ai/evidence/T03/hub-cost-sim.json"
    results["F_cost"] = {"design": "one running d-dimensional sum and a count per model, updated in the row's own transaction; a row's hub mean is (v . sum - 1) / (N - 1)",
                         "swiftInSimulatorDebugBuildOnTheMac": json.load(open(hub_cost))["perRows"] if hub_cost.exists() else None,
                         "perQueryNumpyOnMac": results["J_shippedRule"]["figures"]["perQueryMsNumpyOnMac"],
                         "phone": "recorded by validation/t03.sh (harness hub_cost) in docs/ai/evidence/T03/hub-cost-phone.json"}
    json.dump(clean(results), open(dst, "w"), indent=1, allow_nan=False, default=lambda o: o.item() if hasattr(o, "item") else str(o))
    print(json.dumps({k: results[k] for k in ("A_headline", "B_kAllVsSqrt", "D_termKind", "C_undefined", "E_margin_allRows", "E_margin_gapAllRows", "H_fairPadding", "I_repeatedFacts", "F_cost")}, indent=1, default=lambda o: o.item())[:9000])
    for k, v in results["A_statistics"].items():
        print(k, v["params"]); [print("   ", r) for r in v["perN"]]

main(sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "/tmp/recall-rules3-cache")
