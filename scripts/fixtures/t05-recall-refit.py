#!/usr/bin/env python3
"""T05: the recall fit (context plan 4.10) re-run on the five-week seed of t05-seed.py, with the phone's vectors.

  t05-recall-refit.py args <seed.json>                   -> `embed_dump` arguments: every seeded turn, then the questions
  t05-recall-refit.py fit <seed.json> <dump.json> <out> <c>  -> writes docs/ai/evidence/T05/calibration.json

The decision is the app's (`RecallGate.decide`): s = 2 cos - hq - hr with the hub mean over all other rows, the drop looked for among the rows above the
mean score, gap = (s(best) - s(first row after the largest drop)) / spread. For each question the gap and the rows above the drop are computed over the
whole five-week timeline. The committed cut (docs/ai/evidence/T03/calibration.json) is applied unchanged and a cut is fitted again on this seed (the
midpoint between the highest unrelated gap and the lowest gap of a question whose answer is among the rows above the drop, when they separate). The size of
the block each question would give is recorded as rows and characters (the distribution of the block sizes over the seed).
"""
import importlib.util, json, pathlib, statistics, sys
sys.dont_write_bytecode = True
import numpy as np

ROOT = pathlib.Path(__file__).resolve().parents[2]
def load(name, file):
    sp = importlib.util.spec_from_file_location(name, ROOT / "scripts/fixtures" / file); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); return m
seed = load("t05seed", "t05-seed.py")
recall = load("recallseed", "recall-seed.py")

# Questions whose answer is the planted exchange (the word it holds), and the questions about nothing saved.
POSITIVE = [("What is my name?", "Dana"), ("Where do I live?", "Lisbon"), ("What is my locker number?", "4417"), ("Where are we flying in March?", "March"),
            ("What is my bicycle frame number?", "5528"), ("Which gate does the Madeira ferry leave from?", "3961")]
UNRELATED = recall.UNRELATED

def rows_of(seed_json):
    out = []
    for b in seed_json:
        for t in b["turns"]: out.append(t["text"])
    return out

def decide(R, q):
    N = len(R)
    hub = (R @ R.sum(axis=0) - np.einsum("ij,ij->i", R, R)) / (N - 1)
    cos = R @ q
    s = 2 * cos - cos.mean() - hub
    mean, sd = s.mean(), s.std()
    if sd == 0: return None, []
    order = [i for i in np.argsort(-s) if s[i] > mean]
    if len(order) < 2: return None, []
    drops = [s[order[i]] - s[order[i + 1]] for i in range(len(order) - 1)]
    at = int(np.argmax(drops))
    return float((s[order[0]] - s[order[at + 1]]) / sd), order[: at + 1]

def main():
    cmd = sys.argv[1]
    sj = json.load(open(sys.argv[2]))
    rows = rows_of(sj)
    if cmd == "args":
        print(json.dumps({"rows": rows, "queries": [q for q, _ in POSITIVE] + UNRELATED}))
        return
    dump = (lambda d: d.get("result", d))(json.load(open(sys.argv[3])))
    R = np.array([dump["rows"][t] for t in rows], dtype=np.float64)
    committed = json.load(open(ROOT / "docs/ai/evidence/T03/calibration.json"))
    cut0 = committed["cut"]
    pos, unrel, sizes = [], [], []
    for q, word in POSITIVE:
        g, above = decide(R, np.array(dump["queries"][q], dtype=np.float64))
        hit = any(word.lower() in rows[i].lower() for i in above)
        pos.append({"query": q, "gap": g, "answerAboveDrop": hit, "rowsAboveDrop": len(above), "chars": sum(len(rows[i]) for i in above)})
    for q in UNRELATED:
        g, above = decide(R, np.array(dump["queries"][q], dtype=np.float64))
        unrel.append({"query": q, "gap": g, "rowsAboveDrop": len(above)})
    gaps_pos = [p["gap"] for p in pos if p["answerAboveDrop"] and p["gap"] is not None]
    gaps_un = [u["gap"] for u in unrel if u["gap"] is not None]
    refit = None
    if gaps_pos and gaps_un and min(gaps_pos) > max(gaps_un): refit = (min(gaps_pos) + max(gaps_un)) / 2
    accepted = lambda cut: [p for p in pos if p["gap"] is not None and p["gap"] >= cut]
    blocks = [(p["rowsAboveDrop"], p["chars"]) for p in accepted(cut0)]
    out = {"source": "the phone's embeddings (embed_dump) of the five-week seed of scripts/fixtures/t05-seed.py, scored by the app's rule", "vectors": "phone",
           "embedder": dump["embedder"], "rows": len(rows), "c": int(sys.argv[5]), "committedCut": cut0,
           "atCommittedCut": {"positivesAccepted": len(accepted(cut0)), "positives": len(pos), "unrelatedAccepted": sum(1 for g in gaps_un if g >= cut0), "unrelated": len(unrel)},
           "refitCut": refit, "separates": refit is not None, "highestUnrelatedGap": max(gaps_un) if gaps_un else None, "lowestPositiveGap": min(gaps_pos) if gaps_pos else None,
           "blockSize": {"queriesAccepted": len(blocks), "rows": sorted(r for r, _ in blocks), "characters": sorted(c for _, c in blocks),
                         "medianRows": statistics.median([r for r, _ in blocks]) if blocks else None, "maxRows": max([r for r, _ in blocks], default=None),
                         "medianCharacters": statistics.median([c for _, c in blocks]) if blocks else None, "maxCharacters": max([c for _, c in blocks], default=None)},
           "positives": pos, "unrelated": unrel}
    json.dump(out, open(sys.argv[4], "w"), indent=1)
    print(json.dumps({k: out[k] for k in ("rows", "committedCut", "atCommittedCut", "refitCut", "separates", "blockSize")}, indent=1))

main()
