# Reads score files (numbers only) and prints the counts the plan quotes.
# usage: python3 -I table.py <scores-set1.json> <scores-set2.json>
import json, sys
sets = [json.load(open(f)) for f in sys.argv[1:3]]
def tally(rows, floor, k, cut, ranked=True):
    t = dict(n_ans=0, a1=0, a3=0, n_none=0, e_none=0, n_missing=0, e_missing=0, n_changing=0, year=0, sent=0, short=0, lost=[])
    for r in rows:
        if r["floor"] != floor or r["k"] != k: continue
        res = [x for x in r["results"] if x["closeness"] >= cut]
        if ranked: res.sort(key=lambda x: -x["closeness"])
        t["sent"] += len(res); t["short"] += sum(x["words"] < 20 for x in res)
        if r["kind"] in ("none", "missing"):
            t["n_" + r["kind"]] += 1; t["e_" + r["kind"]] += (len(res) == 0); continue
        t["n_ans"] += 1; t["a1"] += bool(res and res[0]["has_answer"]); a3 = any(x["has_answer"] for x in res); t["a3"] += a3
        if not a3: t["lost"].append(r["i"])
        if r["kind"] == "changing": t["n_changing"] += 1; t["year"] += any(x["has_answer"] and x["has_year"] for x in res)
    return t
def line(t): return (f"in 1 {t['a1']}/{t['n_ans']}  in 1-3 {t['a3']}/{t['n_ans']}  empty: none {t['e_none']}/{t['n_none']} missing {t['e_missing']}/{t['n_missing']}"
                     f"  year {t['year']}/{t['n_changing']}  sent {t['sent']} (under 20 words {t['short']})  not answered {t['lost']}")
for floor in (0, 20):
    for k in (1, 5):
        print(f"== floor {floor} words, {k} passage(s) embedded per page")
        t = [tally(s, floor, k, 0.0, ranked=False) for s in sets]; print("   Brave order, no cut   set1:", line(t[0])); print("                         set2:", line(t[1]))
        for cut in (0.0, 0.70, 0.72, 0.74, 0.75, 0.76, 0.77, 0.78, 0.80, 0.82):
            t = [tally(s, floor, k, cut) for s in sets]
            print(f"   cut {cut:.2f} set1: {line(t[0])}"); print(f"            set2: {line(t[1])}")
