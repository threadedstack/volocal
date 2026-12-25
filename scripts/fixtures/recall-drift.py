#!/usr/bin/env python3
"""How much the phone's embeddings, against the Mac's, can move the gap decisions at the committed cut.

  recall-drift.py [cache dir [phone-dump-run1 phone-dump-run2]]    adds "phoneVsMacDrift" to docs/ai/evidence/T03/calibration.json

1. Per query at the 92 calibration rows: the gap with the Mac's vectors and with the phone's, the decision of each at the cut, sorted by the
   phone gap's distance to the cut. The decisions that could flip are the queries whose Mac and phone gaps straddle the cut or whose distance
   to the cut is within their own Mac-to-phone gap change; the largest change among those is set against the smallest distance to the cut.
2. A perturbation run: Gaussian noise on the phone's unit vectors (renormalised) at per-component magnitudes that bracket the measured
   Mac-to-phone difference (its rms per component, from the measured per-vector difference), 20 trials, fixed seed, flips counted out of all
   decisions (trials x queries).
3. The same at the padded sizes: the filler vectors (the Mac's) perturbed by the measured difference, flips per size and family.
4. The phone's run-to-run variation when two dumps of the calibration set are given: the largest per-vector difference and the flips.
"""
import sys
sys.dont_write_bytecode = True
import importlib.util, json, pathlib
import numpy as np
HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sp = importlib.util.spec_from_file_location("ext", HERE / "recall-rules3-ext.py"); ext = importlib.util.module_from_spec(sp); sp.loader.exec_module(ext)
EV = ROOT / "docs/ai/evidence/T03"
mac = json.load(open(EV / "calibration-vectors-mac.json"))
phone = json.load(open(EV / "phone-embeddings.json"))
cal = json.load(open(EV / "calibration.json"))
cut = cal["cut"]
texts = [r["text"] for r in mac["rows"]]
qtexts = [q["text"] for q in mac["queries"]]
unit = lambda A: A / np.linalg.norm(A, axis=-1, keepdims=True)
Rm = np.array([r["vector"] for r in mac["rows"]], dtype=np.float64); Qm = np.array([q["vector"] for q in mac["queries"]], dtype=np.float64)
Rp = np.array([phone["rows"][t] for t in texts], dtype=np.float64); Qp = np.array([phone["queries"][t] for t in qtexts], dtype=np.float64)
nq = len(qtexts)

def gaps(R, Q, texts_=None, pool=None):
    P = ext.prepare(R, Q, texts_ or [""] * len(R), [[] for _ in range(len(Q))], pool)
    return np.array([ext.rule(P, i, "bd_mean")[0] for i in range(len(Q))], dtype=np.float64)
def decisions(g): return np.isfinite(g) & (g >= cut)

gm, gp = gaps(Rm, Qm), gaps(Rp, Qp)
ok = np.isfinite(gm) & np.isfinite(gp)
dist = np.abs(gp - cut)
table = sorted(({"query": qtexts[i], "macGap": round(float(gm[i]), 4), "phoneGap": round(float(gp[i]), 4), "macPasses": bool(gm[i] >= cut), "phonePasses": bool(gp[i] >= cut),
                 "distanceToCutOnPhone": round(float(dist[i]), 4), "absGapChange": round(float(abs(gm[i] - gp[i])), 4)} for i in range(nq) if ok[i]), key=lambda r: r["distanceToCutOnPhone"])
could_flip = [r for r in table if r["macPasses"] != r["phonePasses"] or r["distanceToCutOnPhone"] <= r["absGapChange"]]
rowdiff = np.linalg.norm(np.vstack([Rm - Rp, Qm - Qp]), axis=1)          # per-vector difference of unit vectors
sigma_measured = float(np.sqrt(np.mean(np.vstack([Rm - Rp, Qm - Qp]) ** 2)))   # rms per component
cos_all = (np.vstack([Rm, Qm]) * np.vstack([Rp, Qp])).sum(axis=1)
drift = {"queriesCompared": int(ok.sum()), "cut": cut,
         "perVectorDifference": {"minCosineMacVsPhone": float(cos_all.min()), "meanCosine": float(cos_all.mean()), "maxNorm": float(rowdiff.max()), "meanNorm": float(rowdiff.mean()),
                                 "rmsPerComponent": sigma_measured, "derivation": "for unit vectors the difference has norm sqrt(2(1-cos)); the rms per component is that over sqrt(384)"},
         "smallestDistanceToCutOnPhone": table[0]["distanceToCutOnPhone"], "nearestQueries": table[:6],
         "queriesThatCouldFlip": could_flip, "largestAbsGapChangeAmongThem": max([r["absGapChange"] for r in could_flip] or [0.0]),
         "decisionsFlippedMacVsPhone": sum(r["macPasses"] != r["phonePasses"] for r in table),
         "fullTableSortedByDistanceToCut": table}
# 2. perturbation of the phone's vectors
rng = np.random.default_rng(20261225)
base = decisions(gp)
sig = [1e-4, 3e-4, sigma_measured, 3e-3]
pert = {}
for s in sig:
    flips = total = 0
    for _ in range(20):
        R2 = unit(Rp + rng.normal(0, s, Rp.shape)); Q2 = unit(Qp + rng.normal(0, s, Qp.shape))
        flips += int((decisions(gaps(R2, Q2)) != base).sum()); total += nq
    pert[f"{s:.5f}"] = {"flips": flips, "decisions": total, "isMeasuredMacVsPhoneMagnitude": s == sigma_measured}
drift["perturbationOfThePhoneVectors"] = {"trials": 20, "seed": 20261225, "perComponentSigma": pert}
# 3. padded sizes: Mac filler perturbed by the measured difference
cache = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else None
if cache and (cache / "filler.npy").exists() and (cache / "filler2.npy").exists():
    fa, fb = np.load(cache / "filler.npy").astype(np.float64), np.load(cache / "filler2.npy").astype(np.float64)
    padded = {}
    for fam in ("household", "topics", "mixed"):
        for n in (400, 4_000, 40_000):
            m = n - len(Rp)
            if fam == "household": F = fa[:m]
            elif fam == "topics": F = fb[:m]
            else:
                idx = np.arange(m); F = np.where((idx % 2 == 0)[:, None], fa[idx // 2], fb[idx // 2])
            ref = decisions(gaps(np.vstack([Rp, F]), Qp))
            flips = total = 0
            trials = 5
            for _ in range(trials):
                F2 = unit(F + rng.normal(0, sigma_measured, F.shape))
                flips += int((decisions(gaps(np.vstack([Rp, F2]), Qp)) != ref).sum()); total += nq
            padded[f"{fam} {n}"] = {"flips": flips, "decisions": total, "trials": trials}
    drift["paddedSizesFillerPerturbedByTheMeasuredDifference"] = padded
# 4. run-to-run
if len(sys.argv) > 3:
    def load(p):
        d = json.load(open(p)); d = d.get("result", d)
        return (np.array([d["rows"][t] for t in texts], dtype=np.float64), np.array([d["queries"][t] for t in qtexts], dtype=np.float64))
    (R1, Q1), (R2, Q2) = load(sys.argv[2]), load(sys.argv[3])
    diff = np.linalg.norm(np.vstack([R1 - R2, Q1 - Q2]), axis=1)
    g1, g2 = gaps(R1, Q1), gaps(R2, Q2)
    drift["phoneRunToRun"] = {"maxPerVectorNorm": float(diff.max()), "vectorsIdentical": bool(diff.max() == 0), "maxAbsGapChange": float(np.nanmax(np.abs(g1 - g2))),
                              "decisionsFlipped": int((decisions(g1) != decisions(g2)).sum()), "decisions": nq,
                              "firstRunVsCommittedMaxNorm": float(np.linalg.norm(np.vstack([R1 - Rp, Q1 - Qp]), axis=1).max())}
print(json.dumps({k: v for k, v in drift.items() if k != "fullTableSortedByDistanceToCut"}, indent=1, default=lambda o: o.item()))
cal["phoneVsMacDrift"] = drift
json.dump(cal, open(EV / "calibration.json", "w"), indent=1, default=lambda o: o.item())
