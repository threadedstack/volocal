#!/usr/bin/env python3
"""Second measurement round for the recall gate (context plan 4.10, decision 14): hub correction on the stored side, z-score over
user rows against all rows, what the best zero-unrelated rule misses, the relabelled queries, strict labels, and per-turn cost.

  recall-rules2.py <bge-small gguf> <results json>

Same corpus, queries and embedding model as recall-rules.py. A fitted cut is the smallest value that lets no unrelated utterance
through; it is judged on 30 random half splits (fit on one half of the unrelated, count on the other half of both classes).
"""
import sys
sys.dont_write_bytecode = True
import json, math, pathlib, random, statistics, time
import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
src = open(HERE / "recall-rules.py").read().replace('if __name__ == "__main__":\n    main(sys.argv[1], sys.argv[2])', "")
ns = {"__file__": str(HERE / "recall-rules.py"), "__name__": "rules"}
exec(compile(src, "rules", "exec"), ns)
POS, UNREL, RELABEL, build, terms, wordpieces = ns["POS"], ns["UNREL"], ns["RELABEL"], ns["build"], ns["terms"], ns["wordpieces"]

def main(gguf, dst):
    rows, db, pieces, rv, pv, qv, queries = build(gguf)
    N, npos = len(rows), len(POS)
    R, Q = np.array(rv, dtype=np.float32), np.array(qv, dtype=np.float32)
    R, Q = R.astype(np.float64), Q.astype(np.float64)
    C = Q @ R.T                                    # query x row cosines
    RR = R @ R.T; np.fill_diagonal(RR, -np.inf)
    k_sqrt = max(1, round(math.sqrt(N)))
    srt = np.sort(RR, axis=1)[:, ::-1]
    srt_fin = srt[:, :N - 1]
    rr = {"sqrtN": srt_fin[:, :k_sqrt].mean(axis=1), "all": srt_fin.mean(axis=1)}
    qs = np.sort(C, axis=1)[:, ::-1]
    rq = {"sqrtN": qs[:, :k_sqrt].mean(axis=1), "all": C.mean(axis=1)}
    user = np.array([r == "user" for _, r, _ in rows])
    # kind rule: a matched query term is several word pieces
    multi = np.zeros_like(C, dtype=bool)
    for qi, q in enumerate(queries):
        for t in terms(q):
            if wordpieces(gguf, t) < 2: continue
            for (ref,) in db.execute("SELECT ref FROM search WHERE search MATCH ?", ('"%s"' % t,)): multi[qi, int(ref) - 1] = True
    def zs(X, over):   # z-score of each query's scores, mean and spread over the rows in `over`
        m, sd = X[:, over].mean(axis=1, keepdims=True), X[:, over].std(axis=1, keepdims=True)
        return (X - m) / np.where(sd == 0, 1, sd)
    allm = np.ones(N, bool)
    mats = {"cosine": C,
            "6a cos - row hub (k=sqrtN)": C - rr["sqrtN"][None, :], "6b cos - row hub (k=all rows)": C - rr["all"][None, :],
            "6c cos - query hub (k=sqrtN)": C - rq["sqrtN"][:, None], "6d CSLS (k=sqrtN)": 2 * C - rq["sqrtN"][:, None] - rr["sqrtN"][None, :],
            "6e CSLS (k=all rows)": 2 * C - rq["all"][:, None] - rr["all"][None, :],
            "7a z (stats over all rows)": zs(C, allm), "7b z (stats over user rows)": zs(C, user)}
    for name in ("6a cos - row hub (k=sqrtN)", "6b cos - row hub (k=all rows)", "6d CSLS (k=sqrtN)", "6e CSLS (k=all rows)"):
        mats["7c z(" + name[:2] + ") stats all"] = zs(mats[name], allm)
        mats["7d z(" + name[:2] + ") stats user"] = zs(mats[name], user)
    def tgt_rows(word):
        s = next(s for s, r, t in rows if r == "user" and word in t.lower()); return [s - 1, s]
    tgt = [tgt_rows(w) for _, _, w in POS]
    rng = random.Random(7)

    def evaluate(X, mode, neg_ids, with_kind, strict=False):
        cand = allm if mode == "all rows" else user
        idx = np.where(cand)[0]
        def q_best(qi, rs): return max(X[qi, r] for r in rs if cand[r])
        pos = [q_best(i, tgt[i]) for i in range(npos)]
        neg = [X[npos + j, idx].max() for j in neg_ids]
        kp = [any(multi[i, r] for r in tgt[i] if cand[r]) for i in range(npos)] if with_kind else [False] * npos
        kn = [bool(multi[npos + j, idx].any()) for j in neg_ids] if with_kind else [False] * len(neg_ids)
        # the cut sees only the unrelated the kind rule does not already let through; the kind rule must itself let none through
        if any(kn) and not strict: return None
        cut = max(neg) + 1e-9
        pp = [kp[i] or pos[i] >= cut for i in range(npos)]
        nn = [kn[j] or neg[j] >= cut for j in range(len(neg))]
        hp, hn, h = [], [], []
        for _ in range(30):
            ip, ineg = list(range(npos)), list(range(len(neg)))
            rng.shuffle(ip); rng.shuffle(ineg)
            c2 = max(neg[i] for i in ineg[:len(neg) // 2]) + 1e-9
            hp.append(sum(kp[i] or pos[i] >= c2 for i in ip[npos // 2:]) / len(ip[npos // 2:]))
            hn.append(sum(neg[i] >= c2 for i in ineg[len(neg) // 2:]) / len(ineg[len(neg) // 2:]))
        return {"cut": round(float(cut), 4), "pass": pp, "neg": nn, "positives": sum(pp), "unrelated": sum(nn),
                "heldOutPositives": round(statistics.mean(hp), 3), "heldOutUnrelatedAccepted": round(statistics.mean(hn), 3)}

    neg_ids = [j for j, q in enumerate(UNREL) if q not in RELABEL]
    strict_ids = list(range(len(UNREL)))
    out = {"saved": N, "positives": npos, "unrelated": len(neg_ids), "relabelled": len(UNREL) - len(neg_ids), "kSqrtN": k_sqrt, "table": []}
    results = {}
    for name, X in mats.items():
        for mode in ("all rows", "user rows only"):
            for kind in (False, True):
                r = evaluate(X, mode, neg_ids, kind)
                if r is None: continue
                results[(name, mode, kind)] = r
                out["table"].append({"rule": name + (" UNION term kind" if kind else ""), "rows": mode, "cut": r["cut"], "positives": f'{r["positives"]}/{npos}',
                                     "unrelatedAccepted": f'{r["unrelated"]}/{len(neg_ids)}', "heldOutPositives": r["heldOutPositives"],
                                     "heldOutUnrelatedAccepted": r["heldOutUnrelatedAccepted"]})
    kind_only = None
    cand_rank = sorted(results.items(), key=lambda kv: (kv[1]["unrelated"], -kv[1]["positives"], kv[1]["heldOutUnrelatedAccepted"]))
    best_key, best = cand_rank[0]
    out["best"] = {"rule": best_key[0] + (" UNION term kind" if best_key[2] else ""), "rows": best_key[1], **{k: best[k] for k in ("cut", "positives", "unrelated", "heldOutPositives", "heldOutUnrelatedAccepted")}}
    # 8: what the best rule misses, by kind
    def category(q, kind, word):
        tw = next(t for s, r, t in rows if r == "user" and word in t.lower())
        long = len(tw.split()) > 20
        if kind == "paraphrase": return "paraphrase"
        words = q.rstrip("?").split()
        if q.replace(" ", "").isdigit() or any(c.isdigit() for c in q) and len(words) <= 3: return "number alone"
        if len(words) == 1 or (len(words) == 2 and "?" not in q and not q.lower().startswith(("what", "who", "where", "when"))): return "name or word alone" + (" (in a long turn)" if long else "")
        return "name inside a question" + (" (in a long turn)" if long else "")
    cats = {}
    for i, (q, kind, w) in enumerate(POS):
        c = category(q, kind, w)
        d = cats.setdefault(c, {"total": 0, "found": 0, "missed": []}); d["total"] += 1
        if best["pass"][i]: d["found"] += 1
        else: d["missed"].append(q)
    out["byKind"] = cats
    # 9: the relabelled queries under the best rule, and strict labels
    X = mats[best_key[0]]; mode, kind = best_key[1], best_key[2]
    cand = allm if mode == "all rows" else user
    rl = []
    for j, q in enumerate(UNREL):
        if q not in RELABEL: continue
        qi = npos + j
        rs = [r for r in range(N) if cand[r] and (X[qi, r] >= best["cut"] or (kind and multi[qi, r]))]
        rl.append({"query": q, "passes": bool(rs), "savedTurn": rows[max(rs, key=lambda r: X[qi, r])][2][:90] if rs else None, "about": RELABEL[q]})
    out["relabelledPassing"] = sum(x["passes"] for x in rl)
    out["relabelledExamples"] = [x for x in rl if x["passes"]][:3]
    out["relabelledAll"] = rl
    strict = evaluate(X, mode, strict_ids, kind, strict=True)
    out["strictLabels"] = None if strict is None else {k: strict[k] for k in ("cut", "positives", "unrelated", "heldOutPositives", "heldOutUnrelatedAccepted")} | {"unrelatedTotal": len(strict_ids)}
    # 10: cost on this Mac, 384 dimensions
    cost = {}
    d = R.shape[1]
    for n in (4_000, 40_000):
        M = np.random.default_rng(1).standard_normal((n, d)).astype(np.float32); M /= np.linalg.norm(M, axis=1, keepdims=True)
        q = M[0]
        def ms(f, reps=20):
            t = time.perf_counter()
            for _ in range(reps): f()
            return round((time.perf_counter() - t) / reps * 1000, 3)
        userm = np.arange(n) % 2 == 0
        scores = M @ q
        rr_all = np.zeros(n, np.float32); kth = np.full(n, -1.0, np.float32)
        k = max(1, round(math.sqrt(n)))
        cost[str(n)] = {
            "scan (cosine of the query against every stored vector), ms": ms(lambda: M @ q),
            "z-score and cut over the scores (mean, spread, max), ms": ms(lambda: ((scores - scores.mean()) / scores.std()).max()),
            "query hub, mean of the k best (partial sort), ms": ms(lambda: np.partition(scores, -k)[-k:].mean()),
            "write: cosine of the new row against all, add to every row's running sum (k = all rows, exact), ms": ms(lambda: np.add(rr_all, M @ q, out=rr_all)),
            "write: update every row's k-nearest mean (k = sqrtN; compares against each row's kth best), ms": ms(lambda: (scores > kth).sum()),
            "from scratch: all rows' neighbour means (N x N product), ms": ms(lambda: M[:min(n, 4000)] @ M.T, 2) if n <= 4000 else round(ms(lambda: M[:2000] @ M.T, 1) * (n / 2000), 1),
        }
    out["costOnThisMac"] = cost
    json.dump(out, open(dst, "w"), indent=1, default=lambda o: o.item() if hasattr(o, "item") else str(o))
    for e in sorted(out["table"], key=lambda e: (int(e["unrelatedAccepted"].split("/")[0]), -int(e["positives"].split("/")[0])))[:14]:
        print(f'{e["rule"][:58]:58s} {e["rows"]:15s} pos {e["positives"]:6s} unrel {e["unrelatedAccepted"]:6s} held-out pos {e["heldOutPositives"]} leak {e["heldOutUnrelatedAccepted"]}')
    print("BEST", out["best"]); print("KIND", {k: f'{v["found"]}/{v["total"]}' for k, v in cats.items()})
    print("RELABELLED passing", out["relabelledPassing"], "of", len(rl), out["relabelledExamples"]); print("STRICT", out["strictLabels"]); print("COST", json.dumps(cost, indent=1))

main(sys.argv[1], sys.argv[2])
