#!/usr/bin/env python3
"""Fits the cut for topic-phrase matching (context plan 4.10, 4.13) the way the plan fits the cut for turns: on the calibration timeline (the 92 rows
of recall-seed.py) with the phone's own vectors, the cut is the middle of the gap between the lowest gap at which an on-topic utterance has its phrase
above the drop and the highest gap at which an unrelated utterance has a phrase above the drop.

  topic-calibrate.py probes                     -> the embed_dump arguments: the 92 rows, the phrases, the on-topic and the unrelated utterances
  topic-calibrate.py fit <embed_dump.json>      -> writes `topicCut` and `topicRows` into docs/ai/evidence/T03/calibration.json
The gate is the app's (`RecallGate.decide`): corrected score 2 cos - hq - hr, drop among the rows above the mean, gap over the spread. A phrase row's
hub mean is its mean cosine to the stored turn vectors, as `TimelineStore.topicCandidates` computes it.
"""
import importlib.util, json, math, pathlib, sys
sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[2]
CAL = ROOT / "docs/ai/evidence/T03/calibration.json"
spec = importlib.util.spec_from_file_location("seed", ROOT / "scripts/fixtures/recall-seed.py")
seed = importlib.util.module_from_spec(spec); spec.loader.exec_module(seed)

PHRASES = ["my dog", "cooking dinner", "my vacation plans"]
ON = {"my dog": ["How is my dog doing today?", "My dog keeps chewing the sofa, what should I do?", "Which dog food is best for a puppy?",
                 "Does my dog need a walk right now?", "I took my dog to the vet yesterday.", "Why does my dog bark at the door?"],
      "cooking dinner": ["What should I cook for dinner tonight?", "Give me an easy dinner recipe.", "I am cooking dinner for four people.",
                         "How long do I roast chicken for dinner?", "I need a vegetarian dinner idea.", "What goes well with pasta for dinner?"],
      "my vacation plans": ["Where should I go on my vacation?", "Help me plan my summer holiday trip.", "What should I pack for my vacation?",
                            "How many days should my vacation be?", "Is it cheap to travel in October for my holiday?", "Book me a hotel for my vacation."]}
OFF = ["What's the capital of Australia?", "Tell me a joke.", "What is the speed of light?", "Good evening", "Should I wear a coat today?",
       "Who won the match last night?",
       "My cat keeps scratching the sofa, what should I do?", "Which cat food is best for a kitten?", "How do I train a horse to jump?",
       "What should I order at the restaurant tonight?", "How do I fix the brakes on my car?", "Which wine goes with a birthday party?",
       "What is the weather like in Paris in March?", "Tell me about the history of Rome.", "How do airplanes stay in the air?",
       "What time does the bank close?", "Explain how a refrigerator works.", "Is a tomato a fruit or a vegetable?"]

def dot(a, b): return sum(x * y for x, y in zip(a, b))

def decide(rows):
    """rows: [(cos, hub, key)] -> (gap, keys above the drop)."""
    hq = sum(r[0] for r in rows) / len(rows)
    sc = [(2 * c - hq - h, k) for c, h, k in rows]
    m = sum(s for s, _ in sc) / len(sc)
    sd = math.sqrt(sum((s - m) ** 2 for s, _ in sc) / len(sc))
    ab = sorted([x for x in sc if x[0] > m], key=lambda x: -x[0])
    drops = [ab[i][0] - ab[i + 1][0] for i in range(len(ab) - 1)]
    at = max(range(len(drops)), key=lambda i: drops[i])
    return (ab[0][0] - ab[at + 1][0]) / sd, [k for _, k in ab[:at + 1]]

def probes():
    turns = [t for t in seed.rows92()]
    return {"rows": turns + PHRASES, "queries": [q for v in ON.values() for q in v] + OFF}

def fit(dump):
    r = dump.get("result", dump)
    turns = seed.rows92(); R, Q = r["rows"], r["queries"]
    V = [R[t] for t in turns]; n = len(V); S = [sum(v[i] for v in V) for i in range(len(V[0]))]
    out, pos, neg = [], [], []
    for kind, qs in [("on", [(p, q) for p, v in ON.items() for q in v]), ("off", [(None, q) for q in OFF])]:
        for phrase, q in qs:
            v = Q[q]
            rows = [(dot(x, v), dot(x, S) / n, ("t", i)) for i, x in enumerate(V)] + [(dot(R[p], v), dot(R[p], S) / n, ("p", p)) for p in PHRASES]
            gap, above = decide(rows)
            phrases = [k[1] for k in above if k[0] == "p"]
            out.append({"kind": kind, "phrase": phrase, "text": q, "gap": gap, "phrasesAboveDrop": phrases})
            if kind == "on" and phrase in phrases: pos.append(gap)
            if kind == "off" and phrases: neg.append(gap)
    if not pos or not neg:
        sys.exit("cannot fit: %d on-topic utterances have their phrase above the drop, %d unrelated ones have a phrase above the drop (both are needed)" % (len(pos), len(neg)))
    # As the turns' cut (4.10): the highest unrelated gap, and the lowest accepted positive's gap above it; the cut is their middle, so no unrelated
    # utterance fires and the positives whose gap is above it are found.
    hi = max(neg)
    above = [g for g in pos if g > hi]
    if not above: sys.exit("no on-topic utterance has a gap above the highest unrelated one (%.4f)" % hi)
    lo = min(above)
    cal = json.load(open(CAL))
    cal["topicCut"] = (lo + hi) / 2
    cal["topicRows"] = {"derivation": "middle of the gap between the highest gap at which an unrelated utterance has a phrase above the drop and the lowest on-topic gap above it (scripts/fixtures/topic-calibrate.py, the phone's vectors)",
                        "highestUnrelatedGap": hi, "lowestPositiveGap": lo, "positives": len(pos), "positivesAboveTheCut": len(above) if False else sum(1 for g in pos if g >= (lo + hi) / 2), "unrelatedWithAPhraseAbove": len(neg), "rows": out}
    json.dump(cal, open(CAL, "w"), indent=2)
    print("topicCut %.4f from %.4f..%.4f" % (cal["topicCut"], hi, lo))

if __name__ == "__main__":
    if sys.argv[1] == "probes": print(json.dumps(probes()))
    elif sys.argv[1] == "fit": fit(json.load(open(sys.argv[2])))
