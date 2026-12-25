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

def prepare(R, Q, texts, mterms):
    """The statistics every rule reads: CSLS scores with the hub mean over all other rows, their spread, and the term-kind matches."""
    N = len(R)
    rr = (R @ R.sum(axis=0) - np.einsum("ij,ij->i", R, R)) / (N - 1)
    C = Q @ R.T
    S = 2 * C - C.mean(axis=1, keepdims=True) - rr[None, :]
    sd = S.std(axis=1)
    db = sqlite3.connect(":memory:")
    db.execute("CREATE VIRTUAL TABLE s USING fts5(text, tokenize='porter unicode61')")
    db.executemany("INSERT INTO s(rowid, text) VALUES (?, ?)", [(i + 1, t) for i, t in enumerate(texts)])
    kind = np.zeros((len(Q), N), bool)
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
        rows = pos_facts[i]
        kind_ok = bool(P["kind"][i, rows].any())
        hit = bool(group & set(rows))
        found.append(kind_ok or (hit and stat >= cut)); pos_stat.append(stat if hit else -np.inf)
    unr_stat, unr_acc = [], []
    for j in neg_ids:
        q = nneg_offset + j
        stat, _ = rule(P, q, name)
        unr_stat.append(stat); unr_acc.append(bool(P["kind"][q].any()) or stat >= cut)
    return found, pos_stat, unr_stat, unr_acc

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
    def config(fam, N, extra_vecs=None, extra_texts=None):
        extra_texts = extra_texts or []
        n = N - nbase - len(extra_texts)
        F, T = family(fam, n)
        R = np.vstack([Rbase] + ([extra_vecs] if extra_vecs is not None and len(extra_texts) else []) + [F])
        return prepare(R, Q, basetexts + extra_texts + T, mterms)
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
    results["I_repeatedFacts"] = {"facts": facts, "factPositives": len(fact_q), "rules": {"gap": "best minus second", "dedupe": "gap to the best row of different text", "a": "gap to the best row outside the best row's near neighbours",
                                  "b": "gap to the first row after the largest drop in the sorted top scores", "c1": "like (a), against the mean of the next ceil(sqrt N) rows outside the group"}, "perRule": table}
