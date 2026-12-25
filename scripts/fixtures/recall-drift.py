#!/usr/bin/env python3
"""How far the phone's embeddings move the gap statistic from the Mac's, against the half-margin of the committed cut.

  recall-drift.py            (reads docs/ai/evidence/T03/calibration-vectors-mac.json and phone-embeddings.json, adds "drift" to calibration.json)

The gap of every calibration query is computed at the 92 calibration rows with the Mac's vectors and with the phone's; the largest
difference of the gaps, and of the vectors' cosines, is set against the cut's half-margin (the distance from the cut to the nearest unrelated
gap below it and the nearest accepted positive gap above it).
"""
import sys
sys.dont_write_bytecode = True
import importlib.util, json, pathlib
import numpy as np
HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sp = importlib.util.spec_from_file_location("ext", HERE / "recall-rules3-ext.py"); ext = importlib.util.module_from_spec(sp); sp.loader.exec_module(ext)
mac = json.load(open(ROOT / "docs/ai/evidence/T03/calibration-vectors-mac.json"))
phone = json.load(open(ROOT / "docs/ai/evidence/T03/phone-embeddings.json"))
texts = [r["text"] for r in mac["rows"]]
qtexts = [q["text"] for q in mac["queries"]]
Rm = np.array([r["vector"] for r in mac["rows"]], dtype=np.float64); Qm = np.array([q["vector"] for q in mac["queries"]], dtype=np.float64)
Rp = np.array([phone["rows"][t] for t in texts], dtype=np.float64); Qp = np.array([phone["queries"][t] for t in qtexts], dtype=np.float64)
def gaps(R, Q):
    P = ext.prepare(R, Q, texts, [[] for _ in qtexts])
    return np.array([ext.rule(P, i, "bd_mean")[0] for i in range(len(qtexts))], dtype=np.float64)
gm, gp = gaps(Rm, Qm), gaps(Rp, Qp)
ok = np.isfinite(gm) & np.isfinite(gp)
cos = lambda A, B: (A * B).sum(axis=1) / (np.linalg.norm(A, axis=1) * np.linalg.norm(B, axis=1))
cal = json.load(open(ROOT / "docs/ai/evidence/T03/calibration.json"))
half = cal["cutDerivation"]["halfMargin"]
cut = cal["cut"]
flip = [qtexts[i] for i in range(len(qtexts)) if ok[i] and ((gm[i] >= cut) != (gp[i] >= cut))]
drift = {"queriesCompared": int(ok.sum()), "maxAbsGapDifference": float(np.abs(gm - gp)[ok].max()), "meanAbsGapDifference": float(np.abs(gm - gp)[ok].mean()),
         "rowsMinCosineMacVsPhone": float(cos(Rm, Rp).min()), "queriesMinCosineMacVsPhone": float(cos(Qm, Qp).min()),
         "halfMarginOfTheCut": half, "decisionsThatFlipAtTheCut": len(flip), "flippedQueries": flip, "marginOverDrift": float(half / max(1e-12, np.abs(gm - gp)[ok].max()))}
print(json.dumps(drift, indent=1))
cal["phoneVsMacDrift"] = drift
json.dump(cal, open(ROOT / "docs/ai/evidence/T03/calibration.json", "w"), indent=1)
