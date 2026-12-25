#!/usr/bin/env python3
"""Recall block wording, measured on the remote form and the local form (context plan 4.10).

  recall-wording.py <results json> [answers per question = 30]

Mac only: the Mac's llama-server (the same GGUF as the phone's default, Qwen3.5-2B Q4_K_S), `/v1/chat/completions`. The remote form is the request
exactly as the app builds it: the system prompt, the user message that carries the block in front of the question, `tools: [look]`, thinking off,
the app's own sampling (`SamplingParams` defaults: temperature 0.7, top_k 40, top_p 0.95, min_p 0.05, repeat penalty 1) with a different seed per
answer. The local form is the same prompt with the assistant turn opened by `[mood:` (the prefill the local path uses). The block holds the planted
exchange of each fact, in each candidate wording; the questions are the committed set's paraphrases of the three planted facts. An answer holds
the fact when it contains the fact's token ("27", "biscuit", "june").
The baseline and the two earlier variants (the first header with bare labels, and the current header with bare labels) are the ones the
measurement recorded in RecallBlock.swift tried; the next four change only the header sentence, the labels, or the order of the two lines; the last three change the structure:
where the block sits (after the question; with an explicit 'answer from these facts' line; as its own message before the question). Re-run it whenever RecallBlock changes.
"""
import sys
sys.dont_write_bytecode = True
import copy, json, pathlib, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parents[2]
URL = "http://100.119.72.125:8080/v1/chat/completions"
# the remote request as the app sent it for the locker turn (system prompt, tool, parameters), taken from the phone: its messages are replaced per answer
BASE = json.load(open(ROOT / "docs/ai/evidence/T03/remote-request-template.json"))
HEADER = "[Facts you remember about the user from earlier conversations, use them if they help]"
FOOTER = "[End of memory]"
# (fact token, question, the user line, the reply line, the date)
FACTS = [("27", "What's my locker combination?", "My locker combination is 27 14 9.", "I'll keep it safe.", "2026-12-14"),
         ("biscuit", "What do I call my beagle?", "My dog is called Biscuit and he is a three year old beagle.", "Biscuit sounds adorable.", "2026-12-06"),
         ("june", "When is Dana getting married?", "My sister Dana's wedding is on June 14.", "I'll remember that.", "2026-12-05")]
WORDINGS = {
    "current: header, 'the user said' / 'you replied'": dict(header=HEADER, user="the user said", reply="you replied", order="ur"),
    "old header, bare user: / assistant:": dict(header="[From memory, may or may not be relevant]", user="user", reply="assistant", order="ur"),
    "current header, bare user: / assistant:": dict(header=HEADER, user="user", reply="assistant", order="ur"),
    "old header, spelled-out labels": dict(header="[From memory, may or may not be relevant]", user="the user said", reply="you replied", order="ur"),
    "header says to answer from them": dict(header="[Facts you remember about the user from earlier conversations; answer from them when the question is about them]", user="the user said", reply="you replied", order="ur"),
    "labels 'the user told you' / 'you answered'": dict(header=HEADER, user="the user told you", reply="you answered", order="ur"),
    "reply line first, then the user line": dict(header=HEADER, user="the user said", reply="you replied", order="ru"),
    # structural candidates: where the block sits in the request (the current wording, a different place)
    "structure: the block after the question": dict(header=HEADER, user="the user said", reply="you replied", order="ur", layout="after"),
    "structure: an 'answer from it' line before the question": dict(header=HEADER, user="the user said", reply="you replied", order="ur", layout="explicit"),
    "structure: the block as its own message before the question": dict(header=HEADER, user="the user said", reply="you replied", order="ur", layout="own"),
}
SAMPLING = {"temperature": 0.7, "top_p": 0.95, "top_k": 40, "min_p": 0.05, "repeat_penalty": 1.0}

def block(w, fact):
    token, q, u, r, day = fact
    lines = {"u": f"{day}, {w['user']}: {u}", "r": f"{day}, {w['reply']}: {r}"}
    return "\n".join([w["header"]] + [lines[c] for c in ("u", "r") if True] if w["order"] == "ur" else [w["header"], lines["r"], lines["u"]]) + "\n" + FOOTER

def ask(w, fact, form, seed):
    b = copy.deepcopy(BASE)
    b.update(SAMPLING); b["seed"] = seed; b["stream"] = False; b["max_tokens"] = 80
    blk, q, layout = block(w, fact), fact[1], w.get("layout", "joined")
    if layout == "own": users = [{"role": "user", "content": blk}, {"role": "user", "content": q}]
    elif layout == "after": users = [{"role": "user", "content": q + "\n" + blk}]
    elif layout == "explicit": users = [{"role": "user", "content": blk + "\nAnswer the question below from these facts when it is about them.\n" + q}]
    else: users = [{"role": "user", "content": blk + "\n" + q}]
    b["messages"] = [b["messages"][0]] + users
    if form == "local": b["messages"].append({"role": "assistant", "content": "[mood:"})
    req = urllib.request.Request(URL, json.dumps(b).encode(), {"Content-Type": "application/json"})
    try:
        text = json.load(urllib.request.urlopen(req, timeout=180))["choices"][0]["message"]["content"]
    except Exception as e:
        return None
    return fact[0] in text.lower()

def main(dst, n):
    jobs = [(name, form, fi, seed) for name in WORDINGS for form in ("remote", "local") for fi in range(len(FACTS)) for seed in range(1, n + 1)]
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda j: ask(WORDINGS[j[0]], FACTS[j[2]], j[1], j[3]), jobs))
    table = {}
    for (name, form, fi, seed), r in zip(jobs, results):
        cell = table.setdefault(name, {}).setdefault(form, {"perQuestion": {}, "holds": 0, "answers": 0, "failedRequests": 0})
        q = cell["perQuestion"].setdefault(FACTS[fi][1], {"holds": 0, "answers": 0})
        if r is None: cell["failedRequests"] += 1; continue
        q["answers"] += 1; q["holds"] += int(r); cell["answers"] += 1; cell["holds"] += int(r)
    for name, forms in table.items():
        for form, c in forms.items(): c["fraction"] = round(c["holds"] / max(1, c["answers"]), 3)
    out = {"model": "Qwen_Qwen3.5-2B-Q4_K_S.gguf on the Mac llama-server", "answersPerQuestion": n, "sampling": SAMPLING, "questions": [f[1] for f in FACTS],
           "wordings": {k: {"header": v["header"], "labels": [v["user"], v["reply"]], "order": "user line then reply line" if v["order"] == "ur" else "reply line then user line", "layout": v.get("layout", "joined")} for k, v in WORDINGS.items()},
           "results": table}
    json.dump(out, open(dst, "w"), indent=1)
    for name, forms in table.items(): print(f"{name:55s} remote {forms['remote']['fraction']:.3f}  local {forms['local']['fraction']:.3f}")

main(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 30)
