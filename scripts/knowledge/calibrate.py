#!/usr/bin/env python3
"""Fits the minimum score of the offline knowledge search (knowledge plan, section 6).

  calibrate.py check --questions questions.json --packs a.vkp [b.vkp ...]
      Checks every question against the pack text, by program: an answerable question names an article that is in a pack and whose text holds the
      answer (and the answer is in the article's first passages for "intro", later for "body"); an uncovered question's subject terms occur in no
      pack; a missing-fact question names an article in a pack that does not hold the fact.
  calibrate.py run --questions questions.json --packs a.vkp [b.vkp ...] --out rows.json
      Sends every question to the app (scripts/device.sh cmd knowledge_calibrate), which runs the app's own search with the cut off, and writes the
      rows it returns together with whether each row's text holds the answer.
  calibrate.py fit --rows rows.json --out docs/ai/evidence/K02/calibration.json
      Fits the cut by the rule and writes the committed calibration.

The rule: the cut is the lowest value (rounded up to 4 decimals) at which no question about a subject no installed pack holds gets a result, that
is, one above the highest closeness among the sized rows of every uncovered question. Everything read from a pack file is untrusted data: it is read
here with sqlite and compared as text only.
"""
import argparse
import json
import math
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEVICE = ROOT / "scripts" / "device.sh"
GROUPS = ("answerable", "uncovered", "missing")
TOP_ROWS = 50   # rows of the ranked list kept per question
BATCH = 10      # questions per harness call


def norm(text):
    return re.sub(r"[^a-z0-9]+", " ", text.lower()).strip()


def load_questions(path):
    data = json.loads(Path(path).read_text())
    qs = data["questions"]
    ids = [q["id"] for q in qs]
    if len(ids) != len(set(ids)):
        raise SystemExit("duplicate question ids")
    for q in qs:
        if q["group"] not in GROUPS:
            raise SystemExit(f"{q['id']}: unknown group {q['group']}")
    return qs


def read_packs(paths):
    """{title: [passage texts in order]} over every pack, and the pack meta."""
    articles, metas = {}, []
    for p in paths:
        con = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        meta = dict(con.execute("select key, value from meta"))
        metas.append({"id": meta["pack_id"], "articles": int(meta["article_count"]), "passages": int(meta["passage_count"]),
                      "format": int(meta["format_version"]), "model_name": meta["model_name"], "model_version": meta["model_version"]})
        for aid, title, first, last in con.execute("select id, title, first_passage, last_passage from articles order by id"):
            rows = con.execute("select text from passages where id between ? and ? order by id", (first, last)).fetchall()
            articles[title] = [r[0] for r in rows]
        con.close()
    return articles, metas


def check(args):
    qs = load_questions(args.questions)
    articles, _ = read_packs(args.packs)
    alltext = norm(" ".join(" ".join(p) for p in articles.values()))
    bad = []
    counts = {g: 0 for g in GROUPS}
    for q in qs:
        counts[q["group"]] += 1
        g = q["group"]
        if g == "answerable":
            art = articles.get(q.get("article"))
            if art is None:
                bad.append(f"{q['id']}: article {q.get('article')!r} is in no pack"); continue
            ans = norm(q["answer"])
            at = [i for i, t in enumerate(art) if ans in norm(t)]
            if not at:
                bad.append(f"{q['id']}: answer {q['answer']!r} is not in the text of {q['article']}"); continue
            first_words = len(" ".join(art[:3]).split())
            intro = at[0] < 3
            if q.get("where") not in ("intro", "body"):
                bad.append(f"{q['id']}: where must be intro or body")
            elif (q["where"] == "intro") != intro:
                bad.append(f"{q['id']}: marked {q['where']} but the answer is in passage {at[0] + 1} of {len(art)}")
            if q.get("style") not in ("asked", "short"):
                bad.append(f"{q['id']}: style must be asked or short")
        elif g == "uncovered":
            for term in q["subject"]:
                if norm(term) in alltext:
                    bad.append(f"{q['id']}: subject term {term!r} occurs in a pack")
        else:
            art = articles.get(q.get("article"))
            if art is None:
                bad.append(f"{q['id']}: article {q.get('article')!r} is in no pack"); continue
            for term in q["absent"]:
                if norm(term) in norm(" ".join(art)):
                    bad.append(f"{q['id']}: {term!r} occurs in {q['article']}")
    print(json.dumps(counts))
    for b in bad:
        print("BAD", b)
    return 1 if bad else 0


def harness(name, payload, timeout=300):
    r = subprocess.run([str(DEVICE), "cmd", name, json.dumps(payload), str(timeout)], capture_output=True, text=True, cwd=ROOT)
    if r.returncode != 0:
        raise SystemExit(f"{name} failed: {r.stdout[-400:]} {r.stderr[-400:]}")
    d = json.loads(r.stdout)
    if not d.get("ok", True):
        raise SystemExit(f"{name} failed: {d.get('error')}")
    return d.get("result", d)


def run(args):
    qs = load_questions(args.questions)
    articles, metas = read_packs(args.packs)
    out = {"packs": metas, "questions": []}
    for i in range(0, len(qs), BATCH):
        chunk = qs[i:i + BATCH]
        res = harness("knowledge_calibrate", {"questions": [q["query"] for q in chunk], "top": TOP_ROWS})
        out.setdefault("model", res["model"])
        out.setdefault("packFormat", res["packFormat"])
        for q, r in zip(chunk, res["results"]):
            ans = norm(q["answer"]) if q["group"] == "answerable" else None
            rows = [{"p": row["passage"], "c": row["cosine"], "s": 1 if row["sized"] else 0,
                     "a": 1 if ans and ans in norm(row["text"]) else 0} for row in r["rows"]]
            out["questions"].append({"id": q["id"], "group": q["group"], "where": q.get("where"), "style": q.get("style"),
                                     "highestSized": r["highestSized"], "rows": rows})
        print(f"{min(i + BATCH, len(qs))}/{len(qs)}", file=sys.stderr)
    Path(args.out).write_text(json.dumps(out))
    return 0


def kept(rows, cut, need_answer):
    """The results at `cut`: the three sized rows of the list that reach it with the highest closeness (a tie keeps its place in the fused list).
    True when one holds the answer (or, for need_answer False, when there is any result)."""
    results = sorted((r for r in rows if r["s"] and r["c"] >= cut), key=lambda r: -r["c"])[:3]
    return any(r["a"] for r in results) if need_answer else bool(results)


def fit_cut(questions):
    """One above the highest sized closeness among the uncovered questions, rounded up to 4 decimals."""
    highest = max((q["highestSized"] for q in questions if q["group"] == "uncovered" and q["highestSized"] is not None), default=None)
    if highest is None:
        raise SystemExit("no uncovered question has a sized row: nothing to fit against")
    cut = math.ceil(highest * 10000) / 10000
    if cut <= highest:
        cut += 0.0001
    return round(cut, 4), highest


def fit(args):
    data = json.loads(Path(args.rows).read_text())
    qs = data["questions"]
    cut, highest = fit_cut(qs)
    worst = next(q["id"] for q in qs if q["group"] == "uncovered" and q["highestSized"] == highest)
    counts = {}
    for g in GROUPS:
        group = [q for q in qs if q["group"] == g]
        k = sum(1 for q in group if kept(q["rows"], cut, g == "answerable"))
        counts[g] = {"questions": len(group), "kept": k, "rejected": len(group) - k}
    cal = {
        "cut": cut,
        "model": data["model"],
        "packFormat": data["packFormat"],
        "rule": "the lowest value, rounded up to 4 decimals, at which no question about a subject no installed pack holds gets a result",
        "cutDerivation": {"highestUncoveredSizedCloseness": highest, "question": worst},
        "packs": data["packs"],
        "counts": counts,
        "topRows": TOP_ROWS,
        "questions": qs,
    }
    Path(args.out).write_text(json.dumps(cal, indent=1) + "\n")
    print(json.dumps({"cut": cut, "counts": counts}))
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("check", "run"):
        p = sub.add_parser(name)
        p.add_argument("--questions", required=True)
        p.add_argument("--packs", nargs="+", required=True)
        if name == "run":
            p.add_argument("--out", required=True)
    p = sub.add_parser("fit")
    p.add_argument("--rows", required=True)
    p.add_argument("--out", required=True)
    args = ap.parse_args()
    return {"check": check, "run": run, "fit": fit}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
