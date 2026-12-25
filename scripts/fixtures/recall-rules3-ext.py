"""Parts H (fair padding) and I (repeated facts) of recall-rules3.py, loaded by it. See recall-rules3.py for the corpus and rules."""
import math, sqlite3
import numpy as np

# Restatements of 15 facts in different words (four each); the companion's reply rows are generic acknowledgements.
RESTATE = {
 "dana": ["Dana is tying the knot on the fourteenth of June, my sister.", "Remember that my sister Dana gets married in mid June.", "June 14 is the day Dana, my sister, has her wedding.", "My sister's big day, with Dana, falls on June fourteenth."],
 "4471": ["The code that opens the garage door is 4471.", "To get into the garage I punch in 4471.", "Garage door keypad: four four seven one.", "If I forget, the garage door code is 4471."],
 "zbigniew": ["Zbigniew, the old neighbour, can be reached on 555 0142.", "I wrote down Zbigniew's number: 555 0142.", "Call Zbigniew on 555 0142 if you need him.", "The phone number I got from Zbigniew is 555 0142."],
 "biscuit": ["Biscuit is the name of my three year old beagle.", "My beagle, who is three, goes by Biscuit.", "I have a beagle called Biscuit, he's three years old.", "The dog's name is Biscuit and he is a beagle of three."],
 "cilantro": ["Cilantro tastes like soap to me, I can't stand it.", "I really hate cilantro, it's soapy.", "No cilantro for me ever, the soap taste is awful.", "I dislike cilantro because it tastes of soap."],
 "radiohead": ["Radiohead is my favourite band.", "My all time favourite group is Radiohead.", "If you ask me who I love most, it's Radiohead.", "I'd pick Radiohead as the best band."],
 "penicillin": ["I'm allergic to penicillin, remember that.", "Penicillin is something I can't take, I'm allergic.", "My allergy is to penicillin.", "Never give me penicillin, I'm allergic to it."],
 "lisbon": ["We're flying to Lisbon in March to celebrate our anniversary.", "Our anniversary trip in March is to Lisbon.", "March means Lisbon for our anniversary.", "For our anniversary we booked flights to Lisbon in March."],
 "subaru": ["I drive a blue 2015 Subaru Outback.", "My car is a Subaru Outback, blue, from 2015.", "The Outback I own is a 2015 Subaru, blue.", "I have a blue Subaru Outback, a 2015 model."],
 "dentist": ["I see the dentist next Tuesday at nine.", "Next Tuesday, nine o'clock, is my dentist appointment.", "My dentist visit is on Tuesday at 9.", "The dentist expects me next Tuesday morning at nine."],
 "marathon": ["I'm training for a half marathon in October.", "October is when I run my half marathon, so I'm training.", "My training is for a half marathon this October.", "There's a half marathon in October that I'm preparing for."],
 "rent": ["The landlord is increasing my rent by two hundred dollars.", "My rent goes up two hundred dollars, says the landlord.", "Rent is rising by $200 because of my landlord.", "I'll pay two hundred more in rent, the landlord decided."],
 "cello": ["I'm learning the cello.", "I've taken up the cello and I'm learning it.", "These days I'm studying the cello.", "Learning to play the cello is my new hobby."],
 "denver": ["My flight to Denver leaves at 6:40 on Friday.", "Friday at 6:40 I fly out to Denver.", "I fly to Denver on Friday, departure 6:40.", "The Denver flight takes off Friday at twenty to seven."],
 "locker": ["My locker combination is 27 14 9.", "The numbers for my locker are 27, 14 and 9.", "To open my locker: 27 14 9.", "Locker combo is twenty seven, fourteen, nine."],
}
REPLIES = ["Got it.", "Noted, thanks for telling me.", "I'll remember that.", "Understood.", "Thanks, that's helpful to know.", "Okay, I've got that."]

def prepare(R, Q, texts, mterms, pool=None, with_kind=True):
    """The statistics every rule reads: CSLS scores with the hub mean over all other rows, their spread, and the term-kind matches.
    `pool`: the rows searched are the first `pool`; the newest rows (the live window) are searched out but stay in every row's hub mean, and the
    query's mean, the spread, the drop and the term-kind matches see the pool only (what the app does)."""
    Ntotal = len(R)
    pool = Ntotal if pool is None else pool
    rr = (R @ R.sum(axis=0) - np.einsum("ij,ij->i", R, R)) / (Ntotal - 1)
    C = Q @ R.T
    hq = C[:, :pool].mean(axis=1, keepdims=True)
    S = (2 * C - hq - rr[None, :])[:, :pool]
    N = pool
    R, rr, C, texts = R[:pool], rr[:pool], C[:, :pool], texts[:pool]
    sd = S.std(axis=1)
    kind = np.zeros((len(Q), N), bool)
    if with_kind:
        db = sqlite3.connect(":memory:")
        db.execute("CREATE VIRTUAL TABLE s USING fts5(text, tokenize='porter unicode61')")
        db.executemany("INSERT INTO s(rowid, text) VALUES (?, ?)", [(i + 1, t) for i, t in enumerate(texts)])
        for qi, ts in enumerate(mterms):
            for t in ts:
                for (rid,) in db.execute("SELECT rowid FROM s WHERE s MATCH ?", ('"%s"' % t,)): kind[qi, rid - 1] = True
    return {"R": R, "S": S, "sd": np.where(sd == 0, np.inf, sd), "rr": rr, "kind": kind, "texts": texts, "N": N, "C": C}

def rule(P, q, name):
    """(statistic, group): the group is the row, or rows, the statistic speaks for."""
    S, sd, N = P["S"][q], P["sd"][q], P["N"]
    order = np.argsort(-S)[: int(math.ceil(math.sqrt(N))) + 2] if N > 40 else np.argsort(-S)
    b = int(order[0])
    def best_outside(group):
        for r in np.argsort(-S):
            if int(r) not in group: return S[r]
        return S[b]
    if name == "gap": return (S[b] - S[order[1]]) / sd, {b}
    if name == "dedupe":   # the same text takes the next row of different text
        group = {i for i, t in enumerate(P["texts"]) if t == P["texts"][b]}
        return (S[b] - best_outside(group)) / sd, group
    if name in ("a", "c1"):   # rows more alike the best row than the best row is to the query are the same memory
        sim = P["R"] @ P["R"][b]
        corr = 2 * sim - P["rr"][b] - P["rr"]
        group = {int(r) for r in np.where(corr > S[b])[0]} | {b}
        if name == "a": return (S[b] - best_outside(group)) / sd, group
        k = int(math.ceil(math.sqrt(N)))
        rest = [S[r] for r in np.argsort(-S) if int(r) not in group][:k]
        return (S[b] - float(np.mean(rest))) / sd, group
    if name.startswith("bd_"):   # (b) with the drop searched over a stated depth
        order_all = np.argsort(-S)
        if name == "bd_all": cand = order_all
        elif name == "bd_sqrt": cand = order_all[: int(math.ceil(math.sqrt(N))) + 1] if N > 40 else order_all
        else: cand = order_all[: int((S > S.mean()).sum())]   # the rows above the query's own mean: a depth the data gives
        if len(cand) < 2: return -np.inf, set()
        t = S[cand]; drops = t[:-1] - t[1:]; i = int(np.argmax(drops))
        return (t[0] - t[i + 1]) / sd, {int(r) for r in cand[: i + 1]}
    if name == "b":   # the first row after the largest drop in the sorted top scores
        k = int(math.ceil(math.sqrt(N))) + 1
        t = S[order[:k]] if N > 40 else S[order]
        drops = t[:-1] - t[1:]; i = int(np.argmax(drops))
        return (t[0] - t[i + 1]) / sd, {int(r) for r in order[: i + 1]}
    raise ValueError(name)

def evaluate(P, name, cut, pos_facts, neg_ids, npos, nneg_offset):
    """positives found (their fact rows hold the group, or the term-kind rule matches a fact row) and unrelated accepted; also the stats."""
    found, pos_stat = [], []
    for i in range(npos):
        stat, group = rule(P, i, name)
        rows = [r for r in pos_facts[i] if r < P["N"]]
        if not rows:   # the fact is in the live window: it is in the prompt, not recalled
            found.append(False); pos_stat.append(-np.inf); continue
        kind_ok = bool(P["kind"][i, rows].any())
        hit = bool(group & set(rows))
        found.append(kind_ok or (hit and stat >= cut)); pos_stat.append(stat if hit else -np.inf)
    unr_stat, unr_acc = [], []
    for j in neg_ids:
        q = nneg_offset + j
        stat, _ = rule(P, q, name)
        unr_stat.append(stat); unr_acc.append(bool(P["kind"][q].any()) or stat >= cut)
    return found, pos_stat, unr_stat, unr_acc

EMB_ID = "bge-small-en-v1.5-q8_0"
PHONE = False

def run(gguf, cache, results, Rbase, basetexts, Q, queries, POS, UNREL, RELABEL, tgt, neg_ids, fvA, textsA, terms, wordpieces, embed_cached, banned, CUT, filler2, NS):
    import json, pathlib
    npos, nbase = len(POS), len(basetexts)
    # ---- the second filler family and the unrelated queries it makes real matches for -----------------------------------------------
    fb = filler2.make(NS[-1] - nbase, banned, terms)
    textsB = [t for _, t in fb]
    fvB = embed_cached(gguf, textsB, pathlib.Path(cache) / "filler2.npy").astype(np.float64)
    cosB = Q[npos:] @ fvB.T
    termsB = [set(terms(t)) for t in textsB]
    excluded = []
    for j in neg_ids:
        qt = set(terms(UNREL[j]))
        shared = [i for i, ts in enumerate(termsB) if len(ts & qt) >= 2]
        close = int((cosB[j] >= 0.85).sum())
        if shared or close:
            excluded.append({"query": UNREL[j], "rowsSharingTwoTerms": len(shared), "rowsAtCosine085": close, "example": textsB[shared[0]] if shared else textsB[int(cosB[j].argmax())]})
    ex_ids = {UNREL.index(e["query"]) for e in excluded}
    neg_h = [j for j in neg_ids if j not in ex_ids]
    mterms = [[t for t in terms(q) if wordpieces(gguf, t) >= 2] for q in queries]
    def family(fam, n):
        if fam == "household": return fvA[:n], textsA[:n]
        if fam == "topics": return fvB[:n], textsB[:n]
        idx = np.arange(n)
        mat = np.where((idx % 2 == 0)[:, None], fvA[idx // 2], fvB[idx // 2])
        return mat, [textsA[i // 2] if i % 2 == 0 else textsB[i // 2] for i in idx]
    def config(fam, N, extra_vecs=None, extra_texts=None, pool=None, noise=None):
        extra_texts = extra_texts or []
        n = N - nbase - len(extra_texts)
        F, T = family(fam, n)
        R = np.vstack([Rbase] + ([extra_vecs] if extra_vecs is not None and len(extra_texts) else []) + [F])
        if noise is None: return prepare(R, Q, basetexts + extra_texts + T, mterms, pool)
        sigma, nrng = noise   # every vector (the calibration rows and queries and the filler) moved by the measured Mac-to-phone difference
        unit = lambda A: A / np.linalg.norm(A, axis=-1, keepdims=True)
        return prepare(unit(R + nrng.normal(0, sigma, R.shape)), unit(Q + nrng.normal(0, sigma, Q.shape)), basetexts + extra_texts + T, mterms, pool, with_kind=False)
    pos_rows = [list(tgt[i]) for i in range(npos)]
    RULES = ["gap", "dedupe", "a", "b", "c1"]
    # ---- H: fair padding, the shipped gap rule -------------------------------------------------------------------------------------------
    H, stats_all = [], {r: [] for r in RULES}
    H_cfg = [(fam, N) for fam in ("household", "topics", "mixed") for N in (400, 4_000, 40_000)]
    unrel_by_cfg = {}
    for fam, N in H_cfg:
        P = config(fam, N)
        row = {"family": fam, "N": N}
        for r in RULES:
            found, pstat, ustat, uacc = evaluate(P, r, CUT if r == "gap" else math.inf, pos_rows, neg_h, npos, npos)
            stats_all[r].append(max(ustat))
            unrel_by_cfg[(fam, N, r)] = (found, pstat, ustat)
        found, pstat, ustat, uacc = evaluate(P, "gap", CUT, pos_rows, neg_h, npos, npos)
        kindp = [bool(P["kind"][i, pos_rows[i]].any()) for i in range(npos)]
        accepted_gap = [pstat[i] for i in range(npos) if found[i] and not kindp[i]]
        refit = max(ustat) + 1e-9
        refit_found = sum(bool(kindp[i] or pstat[i] >= refit) for i in range(npos))
        row.update({"positivesAtShippedCut": f"{sum(found)}/{npos}", "unrelatedAcceptedAtShippedCut": f"{sum(uacc)}/{len(neg_h)}", "highestUnrelatedGap": round(float(max(ustat)), 3),
                    "lowestAcceptedPositiveGap": round(float(min(accepted_gap)), 3) if accepted_gap else None, "refitCutForZero": round(float(refit), 3), "positivesAtRefit": f"{refit_found}/{npos}"})
        H.append(row); print("H", fam, N, row, flush=True)
    results["H_fairPadding"] = {"secondFamilyFrames": filler2.FRAMES, "secondFamilyDistinctUserRows": len({t for (r, t) in fb if r == "user"}), "rowsOfSecondFamily": len(fb),
                                "unrelatedExcludedAsRealMatches": len(excluded), "excluded": excluded, "unrelatedKept": len(neg_h), "table": H}
    # ---- I: repeated facts --------------------------------------------------------------------------------------------------------------
    facts = [w for w in RESTATE]
    fact_q = [i for i, (_, _, w) in enumerate(POS) if w in RESTATE]
    allnew = [t for w in facts for t in RESTATE[w]] + REPLIES
    ev = embed_cached(gguf, allnew, pathlib.Path(cache) / "restate.npy").astype(np.float64)
    vec = {t: ev[i] for i, t in enumerate(allnew)}
    def extras(L, identical):
        texts, vecs, owner = [], [], []
        for w in facts:
            orig_u = tgt[next(i for i in range(npos) if POS[i][2] == w)][0]
            for l in range(L):
                if identical:
                    texts += [basetexts[orig_u], basetexts[orig_u + 1]]; vecs += [Rbase[orig_u], Rbase[orig_u + 1]]
                else:
                    u = RESTATE[w][l]; rp = REPLIES[(l + facts.index(w)) % len(REPLIES)]
                    texts += [u, rp]; vecs += [vec[u], vec[rp]]
                owner += [w, w]
        return texts, (np.array(vecs) if vecs else None), owner
    I_stats = {r: [] for r in RULES}
    I_cfgs = []
    for identical in (False, True):
        for L in (0, 1, 2, 4):
            et, ev_, owner = extras(L, identical)
            P = config("mixed", 4_000, ev_, et)
            facts_rows = {}
            for k, w in enumerate(owner): facts_rows.setdefault(w, []).append(nbase + k)
            pf = []
            for i in range(npos):
                w = POS[i][2]
                pf.append(pos_rows[i] + (facts_rows.get(w, []) if w in RESTATE else []))
            I_cfgs.append((identical, L, P, pf))
            for r in RULES:
                _, _, ustat, _ = evaluate(P, r, math.inf, pf, neg_h, npos, npos)
                I_stats[r].append(max(ustat))
    # the cut each rule needs for zero unrelated at every configuration with both filler families (and at N = 92)
    P92 = prepare(Rbase, Q, basetexts, mterms)
    cuts = {}
    for r in RULES:
        _, _, u92, _ = evaluate(P92, r, math.inf, pos_rows, neg_h, npos, npos)
        cuts[r] = max(stats_all[r] + I_stats[r] + [max(u92)]) + 1e-9
    table = {}
    for r in RULES:
        rows_ = []
        for identical, L, P, pf in I_cfgs:
            found, _, ustat, uacc = evaluate(P, r, cuts[r], pf, neg_h, npos, npos)
            rows_.append({"restatements": L, "identicalText": identical, "factPositivesFound": f"{sum(found[i] for i in fact_q)}/{len(fact_q)}", "allPositivesFound": f"{sum(found)}/{npos}", "unrelatedAccepted": sum(uacc)})
        # positives over the padded timelines at this rule's cut (no restatements)
        pad = []
        for fam, N in H_cfg:
            P = config(fam, N)
            found, _, _, uacc = evaluate(P, r, cuts[r], pos_rows, neg_h, npos, npos)
            pad.append({"family": fam, "N": N, "positives": sum(found), "unrelatedAccepted": sum(uacc)})
        table[r] = {"cutForZeroEverywhere": round(float(cuts[r]), 3), "repeatedFacts": rows_, "padded": pad}
        print("I", r, table[r]["cutForZeroEverywhere"], [x["factPositivesFound"] for x in rows_], [p["positives"] for p in pad], flush=True)
    ctx = dict(P_cfg=None, H_cfg=H_cfg, config=config, npos=npos, neg_h=neg_h, pos_rows=pos_rows, Rbase=Rbase, basetexts=basetexts, Q=Q, mterms=mterms, POS=POS, UNREL=UNREL,
               RELABEL=RELABEL, neg_ids=neg_ids, I_cfgs=I_cfgs, family=family)
    results["J_shippedRule"] = run_j(ctx)
    J = results["J_shippedRule"]
    import hashlib
    root = pathlib.Path(__file__).resolve().parents[2]
    calib = {"embedder": {"id": EMB_ID, "file": "bge-small-en-v1.5-q8_0.gguf", "sha256": hashlib.sha256(open(gguf, "rb").read()).hexdigest()},
             "vectors": "phone" if PHONE else "mac", "rule": "gap after the largest drop on the hub-corrected cosine, or term kind", "depth": J["depthName"],
             "cut": J["cutExact"], "cutRounded": J["cut"], "cutDerivation": J["cutDerivation"],
             "strictLabelsBesideHeadline": {"headline": {"unrelatedAcceptedBase92": J["figures"]["base 92"]["unrelatedAccepted"], "unrelatedAcceptedMixed4000": J["figures"]["mixed 4000"]["unrelatedAccepted"]},
                                            "strict": {"base 92": J["figures"]["base 92"]["strict"], "mixed 4000": J["figures"]["mixed 4000"]["strict"]},
                                            "relabelledPassing": {"base 92": J["figures"]["base 92"]["relabelledPassing"], "mixed 4000": J["figures"]["mixed 4000"]["relabelledPassing"]}}, "definition": J["figures"]["definition"], "calibrationRows": len(basetexts), "positives": npos, "unrelated": len(neg_h),
             "positivesFoundAtBase92": J["figures"]["base 92"]["positivesFound"], "positivesFoundAtMixed4000": J["figures"]["mixed 4000"]["positivesFound"],
             "scripts": "scripts/fixtures/recall-rules3.py, recall-rules3-ext.py, recall-filler2.py; evidence rules3-results.json (J_shippedRule)"}
    json.dump(calib, open(root / "docs/ai/evidence/T03/calibration.json", "w"), indent=1, default=lambda o: o.item())
    P92 = prepare(Rbase, Q, basetexts, mterms)
    found92, _, ustat92, uacc92 = evaluate(P92, J["depthName"], J["cutExact"], pos_rows, neg_h, npos, npos)
    fixture = {"embedder": EMB_ID, "rows": [{"role": "user" if i % 2 == 0 else "assistant", "text": t, "vector": [round(float(x), 6) for x in Rbase[i]]} for i, t in enumerate(basetexts)],
               "queries": [{"text": queries[i], "vector": [round(float(x), 6) for x in Q[i]], "multiPieceTerms": mterms[i]} for i in range(len(queries))],
               "positives": [{"query": i, "factRows": pos_rows[i]} for i in range(npos)], "unrelated": [npos + j for j in neg_h], "relabelled": [npos + j for j, q in enumerate(UNREL) if q in RELABEL],
               "cut": J["cutExact"], "depth": J["depthName"], "foundAtBase92": [bool(x) for x in found92], "unrelatedAcceptedAtBase92": int(sum(uacc92))}
    json.dump(fixture, open(root / "VolocalTests/Resources/recall-calibration-vectors.json", "w"), separators=(",", ":"))
    # the word-piece count of every query term as `llama-tokenize --no-bos --no-parse-special` gives it: the app's `wordPieces` must agree
    json.dump({"embedder": EMB_ID, "counts": {t: wordpieces(gguf, t) for q in queries for t in terms(q)}}, open(root / "VolocalTests/Resources/recall-wordpieces.json", "w"), indent=1, sort_keys=True)
    results["I_repeatedFacts"] = {"facts": facts, "factPositives": len(fact_q), "rules": {"gap": "best minus second", "dedupe": "gap to the best row of different text", "a": "gap to the best row outside the best row's near neighbours",
                                  "b": "gap to the first row after the largest drop in the sorted top scores", "c1": "like (a), against the mean of the next ceil(sqrt N) rows outside the group"}, "perRule": table}


def run_j(c):
    """J: the depth of the drop search for the shipped rule (b), then every figure measured for the old gap, for the winning depth."""
    import statistics, random, time, json, pathlib
    P_cfg, H_cfg, config, prepare_, evaluate_ = c["P_cfg"], c["H_cfg"], c["config"], prepare, evaluate
    npos, neg_h, pos_rows, Rbase, basetexts, Q, mterms = c["npos"], c["neg_h"], c["pos_rows"], c["Rbase"], c["basetexts"], c["Q"], c["mterms"]
    POS, UNREL, RELABEL, neg_ids = c["POS"], c["UNREL"], c["RELABEL"], c["neg_ids"]
    DEPTHS = {"(i) all rows": "bd_all", "(ii) top ceil(sqrt N)+1": "bd_sqrt", "(iii) rows above the query's mean": "bd_mean"}
    cfgs = [("base", 92)] + [(f, n) for f in ("household", "topics", "mixed") for n in (400, 4_000, 40_000)]
    built = {}
    def get(f, n):
        if (f, n) not in built: built[(f, n)] = prepare(Rbase, Q, basetexts, mterms) if f == "base" else config(f, n)
        return built[(f, n)]
    facts_cfgs = c["I_cfgs"]
    out = {"depths": {}}
    stats = {}
    for label, rname in DEPTHS.items():
        unr, rows_ = [], []
        for f, n in cfgs:
            found, pstat, ustat, _ = evaluate(get(f, n), rname, math.inf, pos_rows, neg_h, npos, npos)
            unr.append(max(ustat)); stats[(rname, f, n)] = (pstat, ustat)
        factu = []
        for identical, L, P, pf in facts_cfgs:
            _, ps, us, _ = evaluate(P, rname, math.inf, pf, neg_h, npos, npos); factu.append(max(us)); stats[(rname, "facts", identical, L)] = (ps, us)
        cut = max(unr + factu) + 1e-9
        res = {"cutForZeroEverywhere": round(float(cut), 4), "cutExact": float(cut), "positives": {}, "factsFound": {}}
        for f, n in cfgs:
            found, _, _, uacc = evaluate(get(f, n), rname, cut, pos_rows, neg_h, npos, npos)
            res["positives"][f"{f} {n}"] = f"{sum(found)}/{npos} (unrelated {sum(uacc)})"
        fact_q = [i for i, (_, _, w) in enumerate(POS) if w in RESTATE]
        for identical, L, P, pf in facts_cfgs:
            found, _, _, uacc = evaluate(P, rname, cut, pf, neg_h, npos, npos)
            res["factsFound"][f"{'identical' if identical else 'different'} {L}"] = f"{sum(found[i] for i in fact_q)}/{len(fact_q)}"
        out["depths"][label] = res; print("J", label, res["cutForZeroEverywhere"], flush=True)
    def total(label):
        r = out["depths"][label]["positives"]; return sum(int(v.split("/")[0]) for v in r.values())
    # the winner: zero unrelated everywhere by construction; then most positives; a depth with no picked width wins when within two positives
    sq, al, mn = (total(l) for l in DEPTHS)
    order = sorted(DEPTHS, key=lambda l: -total(l))
    free = [l for l in DEPTHS if "sqrt" not in l]
    best_free = max(free, key=total)
    win = best_free if total(best_free) >= sq - 2 else "(ii) top ceil(sqrt N)+1"
    rname = DEPTHS[win]
    # Noise: the measured Mac-to-phone difference (rms per component of the unit-vector differences) applied to every vector, 5 trials per
    # configuration, fixed seed. The unrelated gaps under that noise and the accepted positives under it feed the cut.
    noise_runs = {}
    mac_path = pathlib.Path(__file__).resolve().parents[2] / "docs/ai/evidence/T03/calibration-vectors-mac.json"
    sigma = None
    if PHONE and mac_path.exists():
        mac = json.load(open(mac_path))
        Rm = np.array([r["vector"] for r in mac["rows"]], dtype=np.float64); Qm = np.array([q["vector"] for q in mac["queries"]], dtype=np.float64)
        sigma = float(np.sqrt(np.mean(np.vstack([Rm - Rbase, Qm - Q]) ** 2)))
        nrng = np.random.default_rng(20261225)
        trials = 5
        for f, n in cfgs:
            for t in range(trials):
                if f == "base":
                    unit_ = lambda A: A / np.linalg.norm(A, axis=-1, keepdims=True)
                    P = prepare(unit_(Rbase + nrng.normal(0, sigma, Rbase.shape)), unit_(Q + nrng.normal(0, sigma, Q.shape)), basetexts, mterms, with_kind=False)
                else:
                    P = config(f, n, None, None, None, (sigma, nrng))
                _, ps, us, _ = evaluate(P, rname, math.inf, pos_rows, neg_h, npos, npos)
                stats[(rname, "noise", f, n, t)] = (ps, us); noise_runs[(f, n, t)] = (ps, us)
            print("J noise", f, n, flush=True)
    # The cut: the middle between the highest unrelated gap and the lowest accepted positive gap above it, over every configuration.
    ustar = max(max(v[1]) for k, v in stats.items() if k[0] == rname)
    above = [x for k, v in stats.items() if k[0] == rname for x in v[0] if np.isfinite(x) and x > ustar]
    lowest = min(above)
    cut = (ustar + lowest) / 2
    ustar_clean = max(max(v[1]) for k, v in stats.items() if k[0] == rname and "noise" not in k)
    above_clean = [x for k, v in stats.items() if k[0] == rname and "noise" not in k for x in v[0] if np.isfinite(x) and x > ustar_clean]
    out["cutDerivation"] = {"measuredNoisePerComponent": sigma, "noiseTrialsPerConfiguration": 5 if sigma else 0,
                            "highestUnrelatedGapAtTheCommittedVectors": float(ustar_clean), "lowestAcceptedPositiveAboveItAtTheCommittedVectors": float(min(above_clean)),
                            "plainMidpointAtTheCommittedVectors": float((ustar_clean + min(above_clean)) / 2),
                            "highestUnrelatedGap": float(ustar), "lowestAcceptedPositiveGapAboveIt": float(lowest), "cut": float(cut), "halfMargin": float((lowest - ustar) / 2),
                            "zeroOnlyCut": float(ustar + 1e-9)}
    fin = lambda x: round(float(x), 4) if np.isfinite(x) else None
    flips = []
    for (f_, n_, t_), (ps_, us_) in noise_runs.items():
        ref = stats[(rname, f_, n_)]
        for i in range(npos):
            b_, a_ = ref[0][i] >= cut, ps_[i] >= cut
            if a_ != b_: flips.append({"configuration": f"{f_} {n_}", "trial": t_, "query": POS[i][0], "kind": "positive", "direction": "accepted" if a_ else "lost", "gapBefore": fin(ref[0][i]), "gapAfter": fin(ps_[i])})
        for j in range(len(neg_h)):
            b_, a_ = ref[1][j] >= cut, us_[j] >= cut
            if a_ != b_: flips.append({"configuration": f"{f_} {n_}", "trial": t_, "query": UNREL[neg_h[j]], "kind": "unrelated", "direction": "accepted" if a_ else "lost", "gapBefore": fin(ref[1][j]), "gapAfter": fin(us_[j])})
    perconf = {}
    for fl in flips: perconf[fl["configuration"]] = perconf.get(fl["configuration"], 0) + 1
    out["noiseFlipsAtTheCut"] = {"trialsPerConfiguration": 5 if sigma else 0, "decisionsPerConfiguration": 5 * (npos + len(neg_h)) if sigma else 0,
                                 "byKindAndDirection": {f"{k} {d}": sum(1 for x in flips if x["kind"] == k and x["direction"] == d) for k in ("positive", "unrelated") for d in ("accepted", "lost")},
                                 "perConfiguration": perconf, "flips": flips}
    out["totalsOverConfigs"] = {l: total(l) for l in DEPTHS}; out["winner"] = win; out["cut"] = cut; out["cutExact"] = float(cut); out["depthName"] = rname
    # ---- figures for the winner ---------------------------------------------------------------------------------------------------------
    def categories():
        def cat(q, kind, word):
            tw = next(t for i, t in enumerate(basetexts) if i % 2 == 0 and word in t.lower()); long = len(tw.split()) > 20
            if kind == "paraphrase": return "paraphrase"
            words = q.rstrip("?").split()
            if any(ch.isdigit() for ch in q) and len(words) <= 3: return "number alone"
            if len(words) == 1 or (len(words) == 2 and "?" not in q and not q.lower().startswith(("what", "who", "where", "when"))): return "name or word alone" + (" (long turn)" if long else "")
            return "name inside a question" + (" (long turn)" if long else "")
        return [cat(q, k, w) for q, k, w in POS]
    cats = categories()
    rng = random.Random(7)
    G = {"definition": "gap g = (s(best) - s(first row after the largest drop)) / spread, s = 2 cos - hq - hr, hub means over all other rows; depth: " + win}
    for f, n in (("base", 92), ("mixed", 4_000)):
        P = get(f, n)
        found, pstat, ustat, uacc = evaluate(P, rname, cut, pos_rows, neg_h, npos, npos)
        kinds = {}
        for ct, ok in zip(cats, found):
            d = kinds.setdefault(ct, {"found": 0, "missed": 0}); d["found" if ok else "missed"] += 1
        kp = [bool(P["kind"][i, pos_rows[i]].any()) for i in range(npos)]
        hp, hn = [], []
        for _ in range(30):
            ip, ineg = list(range(npos)), list(range(len(neg_h))); rng.shuffle(ip); rng.shuffle(ineg)
            cc = max(ustat[j] for j in ineg[:len(ineg) // 2]) + 1e-9
            tp, tn = ip[npos // 2:], ineg[len(ineg) // 2:]
            hp.append(sum(kp[i] or pstat[i] >= cc for i in tp) / len(tp))
            hn.append(sum(bool(P["kind"][npos + neg_h[j]].any()) or ustat[j] >= cc for j in tn) / len(tn))
        rel = [j for j, q in enumerate(UNREL) if q in RELABEL]
        _, _, ur, ura = evaluate(P, rname, cut, pos_rows, rel, npos, npos)
        allu = list(range(len(UNREL)))
        _, _, us_all, ua_all = evaluate(P, rname, cut, pos_rows, allu, npos, npos)
        sc = max(us_all) + 1e-9
        fnd2, _, _, uacc2 = evaluate(P, rname, sc, pos_rows, allu, npos, npos)
        G[f"{f} {n}"] = {"positivesFound": f"{sum(found)}/{npos}", "byKind": kinds, "unrelatedAccepted": f"{sum(uacc)}/{len(neg_h)}",
                         "heldOutPositivesFraction": round(statistics.mean(hp), 3), "heldOutUnrelatedAcceptedFraction": round(statistics.mean(hn), 3),
                         "relabelledPassing": f"{sum(ura)}/{len(rel)}", "strict": {"unrelatedAcceptedAtCut": f"{sum(ua_all)}/{len(allu)}", "refitCut": round(float(sc), 4),
                         "positivesAtRefit": sum(fnd2), "unrelatedAcceptedAtRefit": sum(uacc2)}}
    tiny = {}
    for n in (2, 3, 5, 24):
        P = prepare(Rbase[:n], Q, basetexts[:n], mterms)
        rows_present = [i for i in range(npos) if any(r < n for r in pos_rows[i])]
        pr = [[r for r in pos_rows[i] if r < n] for i in range(npos)]
        found, pstat, ustat, uacc = evaluate(P, rname, cut, [x if x else [0] for x in pr], neg_h, npos, npos)
        tiny[str(n)] = {"positivesWithRowPresent": len(rows_present), "positivesAccepted": sum(found[i] for i in rows_present), "unrelatedAccepted": sum(uacc),
                        "maxGap": round(float(max([x for x in ustat + list(pstat) if np.isfinite(x)] or [float("nan")])), 3)}
    G["firstRows"] = tiny
    margin = {}
    for f, n in cfgs:
        P = get(f, n)
        found, pstat, ustat, _ = evaluate(P, rname, cut, pos_rows, neg_h, npos, npos)
        kp = [bool(P["kind"][i, pos_rows[i]].any()) for i in range(npos)]
        acc = [pstat[i] for i in range(npos) if found[i] and not kp[i]]
        margin[f"{f} {n}"] = {"lowestAcceptedPositive": round(float(min(acc)), 3) if acc else None, "highestUnrelated": round(float(max(ustat)), 3)}
    G["marginAtShippedCutAtTheCommittedVectors"] = margin
    cost = {}
    for n in (92, 400, 4_000, 40_000):
        M = np.random.default_rng(1).standard_normal((n, Rbase.shape[1])).astype(np.float32); M /= np.linalg.norm(M, axis=1, keepdims=True)
        q = M[0]; rrs = (M @ M.sum(axis=0) - 1) / (n - 1)
        def one():   # as the app does it: one scan, the hub correction, the mean and spread, the rows above the mean sorted, the largest drop
            cs = M @ q; sc = 2 * cs - cs.mean() - rrs; sdv = sc.std()
            top = np.sort(sc[sc > sc.mean()])[::-1]
            d = top[:-1] - top[1:]; i = int(d.argmax()); return (top[0] - top[i + 1]) / sdv
        reps = 200 if n < 4_000 else 30
        t = time.perf_counter()
        for _ in range(reps): one()
        cost[str(n)] = round((time.perf_counter() - t) / reps * 1000, 3)
    G["perQueryMsNumpyOnMac"] = cost
    # Held out with the shipped derivation: per split the cut is re-fitted on one half of the queries by the same rule as the shipped cut (above the highest
    # unrelated gap over every configuration and noise trial, then the midpoint to the lowest accepted positive gap above it) and counted on the other half.
    entries = [v for k, v in stats.items() if k[0] == rname]
    held = {}
    for key in (("base", 92), ("mixed", 4_000)):
        P = get(*key)
        ps0, us0 = stats[(rname,) + key]
        kp = [bool(P["kind"][i, pos_rows[i]].any()) for i in range(npos)]
        kn = [bool(P["kind"][npos + neg_h[j]].any()) for j in range(len(neg_h))]
        a_, b_ = [], []
        for _ in range(30):
            ip, ineg = list(range(npos)), list(range(len(neg_h))); rng.shuffle(ip); rng.shuffle(ineg)
            trp, trn, tep, ten = ip[:npos // 2], ineg[:len(ineg) // 2], ip[npos // 2:], ineg[len(ineg) // 2:]
            u_ = max(v[1][j] for v in entries for j in trn)
            ab_ = [v[0][i] for v in entries for i in trp if np.isfinite(v[0][i]) and v[0][i] > u_]
            c_ = (u_ + min(ab_)) / 2 if ab_ else u_ + 1e-9
            a_.append(sum(kp[i] or ps0[i] >= c_ for i in tep) / len(tep)); b_.append(sum(kn[j] or us0[j] >= c_ for j in ten) / len(ten))
        held[f"{key[0]} {key[1]}"] = {"positivesFraction": round(statistics.mean(a_), 3), "unrelatedAcceptedFraction": round(statistics.mean(b_), 3), "splits": 30}
    G["heldOutShippedDerivation"] = held
    # the margin at the shipped cut at the committed vectors and under the measured noise, per configuration
    mn = {}
    for f_, n_ in cfgs:
        runs = [v for k, v in stats.items() if k[0] == rname and k[1] == "noise" and k[2] == f_ and k[3] == n_]
        if not runs: continue
        accepted = [x for ps_, _ in runs for x in ps_ if np.isfinite(x) and x >= cut]
        mn[f"{f_} {n_}"] = {"lowestAcceptedPositive": fin(min(accepted)) if accepted else None, "highestUnrelated": fin(max(max(us_) for _, us_ in runs)), "trials": len(runs)}
    G["marginAtShippedCutUnderNoise"] = mn
    # the newest K rows are the live window: searched out, but in every row's hub mean
    excl = {}
    plan = [(2, [1]), (3, [1, 2]), (5, [1, 2, 3]), (24, [2, 8, 16]), (92, [2, 10, 40])]
    for n, ks in plan:
        for k in ks:
            P = prepare(Rbase[:n], Q, basetexts[:n], mterms, n - k)
            pr = [[r for r in pos_rows[i] if r < n] or [0] for i in range(npos)]
            eligible = [i for i in range(npos) if any(r < n - k for r in pos_rows[i])]
            found, _, us, uacc = evaluate(P, rname, cut, pr, neg_h, npos, npos)
            excl[f"N={n} K={k}"] = {"rowsSearched": n - k, "positivesEligible": len(eligible), "positivesFound": sum(found[i] for i in eligible), "unrelatedAccepted": sum(uacc),
                                    "highestUnrelatedGap": round(float(max([x for x in us if np.isfinite(x)] or [float("nan")])), 3)}
    for n, ks in [(400, [10, 50, 360]), (4_000, [10, 50, 360])]:
        for k in ks:
            P = config("mixed", n, None, None, n - k)
            eligible = [i for i in range(npos) if any(r < n - k for r in pos_rows[i])]
            found, _, us, uacc = evaluate(P, rname, cut, pos_rows, neg_h, npos, npos)
            excl[f"N={n} K={k}"] = {"rowsSearched": n - k, "positivesEligible": len(eligible), "positivesFound": sum(found[i] for i in eligible), "unrelatedAccepted": sum(uacc),
                                    "highestUnrelatedGap": round(float(max(us)), 3)}
    G["liveWindowExcluded"] = excl
    out["positivesAtTheCutPerConfiguration"] = {}
    for f, n in cfgs:
        fnd_, _, us_, ua_ = evaluate(get(f, n), rname, cut, pos_rows, neg_h, npos, npos)
        out["positivesAtTheCutPerConfiguration"][f"{f} {n}"] = {"positivesFound": int(sum(fnd_)), "positives": npos, "unrelatedAccepted": int(sum(ua_)), "unrelatedTotal": len(neg_h)}
    out["figures"] = G
    return out
