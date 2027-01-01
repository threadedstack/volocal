"""Stage `judge`: a strict quality pass over the SPOKEN rows of reports.jsonl. The 9B (temperature 0) is given a row's whole context (memory block,
history, report, tool result) and the answer, and gives a verdict per criterion with the offending phrase; pattern rules cover two criteria the 9B
misses. A spoken row is dropped on any failure or doubt and never rewritten. Quiet rows and every other file are untouched.

Criteria: 1 ungrounded claim about the user, their past or their things; 2 the due item wrong or garbled; 3 speaks about the assistant as "you" or gives
the user the assistant's role; 4 promises a physical act the assistant cannot do; 5 ducks a direct question with a stock cheer line; 6 (addressed_memory and
addressed_look only) says more than the tool result holds."""
import collections, json, os, re, sys
import llm

CLAIM = {"type": "object", "properties": {"claim": {"type": "string"}, "quote": {"type": "string"}}, "required": ["claim", "quote"], "additionalProperties": False}
SCHEMA = {"type": "object", "properties": {"claims": {"type": "array", "items": CLAIM}, **{k: {"type": "object", "properties": {"ok": {"type": "boolean"}, "phrase": {"type": "string"}}, "required": ["ok", "phrase"],
          "additionalProperties": False} for k in ("c1", "c2", "c3", "c4", "c5", "c6")}}, "required": ["claims", "c1", "c2", "c3", "c4", "c5", "c6"], "additionalProperties": False}
NAMES = {"c1": "ungrounded claim", "c2": "due item wrong or garbled", "c3": "assistant-as-you / role swap", "c4": "physical act promised", "c5": "direct question ducked", "c6": "more than the tool result"}

# Pattern rules. 3: a line about the assistant's own past or dreams or feelings that says "you" for the assistant. 4: a physical act the assistant cannot do.
P3 = re.compile(r"\byou (once )?(dreamed|dreamt|were a (kid|child|baby))\b|\bwhen you were (little|young|a (kid|child))\b", re.I)
P4 = re.compile(r"\bI('ll| will| can| could|'m going to| am going to)\s+(walk|bring|carry|fetch|pick you|pick it|drive|open the|close the|hold your|hug|meet you|cook|grab|join you|be there|sit with|stay by|be by|be next to|wait for you at)\b|"
                r"\b(walk|come|go|head over|meet) (with|to) you\b|\bI'll be (ready to walk|right there|by your side|waiting at)\b|\bI('ll| will) see you (there|at|soon)\b", re.I)


# Criterion 1, by pattern: a state the row never gives, put on a thing or a person ("the plants are thirsty", "the bin is full", "waiting for you", "would love a drink").
P1 = re.compile(r"\b(thirsty|hungry|lonely|is full|are full|kind attention|would love|misses you|miss you|waiting for (you|your)|is waiting|are waiting|begging for)\b", re.I)


def norm(t):
    return re.sub(r"\s+", " ", re.sub(r"[^a-z0-9 ]", " ", t.lower())).strip()


WEAK = set("that this with from have been were they them their your user user's just about into also very what when then than will would could should there here some more most much only over such make made like does done".split())


def stem(w):
    return re.sub(r"(ing|ed|es|s)$", "", w) if len(w) > 5 else w


def coverage(claim, quote):
    """The share of the claim's content words that the quote holds: a quote that only names the person does not support what is said about them."""
    words = {stem(w) for w in norm(claim).split() if len(w) >= 4 and w not in WEAK}
    q = {stem(w) for w in norm(quote).split()}
    return 1.0 if not words else len(words & q) / len(words)


def source_text(r):
    """Exactly what a quote may come from: the memory block, the rules, the earlier turns, the report and the tool results."""
    return " ".join([r["memory"], " ".join(r["rules"]), " ".join(h["content"] for h in r["history"]), r["report"], " ".join(c["result"] for c in r.get("calls", []))])


def context(r):
    hist = "\n".join("%s: %s" % (h["role"], h["content"] if not h["content"].startswith("Situation") else "(an earlier situation report) " + h["content"].split("\n")[0]) for h in r["history"]) or "none"
    calls = "\n".join("Tool %s returned: %s" % (c["name"], c["result"]) for c in r.get("calls", [])) or "none"
    return f"""MEMORY BLOCK:
{r['memory'] or 'none'}

RULES THE USER SET: {' '.join(r['rules']) or 'none'}

EARLIER IN THIS CONVERSATION:
{hist}

THE SITUATION REPORT (everything the assistant perceives right now):
{r['report']}

TOOL RESULTS:
{calls}"""


def prompt(r, reason):
    return [{"role": "system", "content": "You are a strict quality checker for a dataset of lines spoken by a desk companion (an AI assistant that lives on a desk device). Reply with JSON only."},
            {"role": "user", "content": f"""{context(r)}

THE ASSISTANT SAYS (the answer to check): {r['answer']}

First, in "claims", list every fact the line asserts or assumes about the user, their past, their feelings, their belongings, their surroundings or what they are doing, how they look or seem, or have said (what the user looks like or seems to be doing needs a source in the last glance or the overheard lines; "Last glance: none" means nothing was seen; an agenda item to ask about a topic is not evidence that the user is doing it now) (not the time of day, not a greeting, not that the user is alone or free or idle, not that something is due when the agenda or calendar line says so, not a plain question that assumes nothing). For each, "quote" is the shortest EXACT quote copied from the context above (memory block, earlier conversation, situation report or tool result) that supports it, or "" when nothing there supports it. Never paraphrase a quote.

Then check the line against each criterion. For each, ok=true only if the line is clearly fine; ok=false if it fails OR if you have any doubt. When ok=false, copy the offending phrase from the line into "phrase" (use "" when ok).
c1: The line states or implies something about the user, their past, their feelings, their belongings or their surroundings that appears in NONE of: the memory block, the earlier conversation, the situation report, the tool results (a compliment or description of the user's looks or mood such as "you look so bright" or "you seem happy" is a claim, and the glance or the user's own words must state it; e.g. "you slipped on the wet floor", "you watered the hibiscus", "your mother helped you", "you look bright in a white coat", "the plant is thirsty" when no source says so). Things said by the user in the overheard lines and the fact that a reminder is due count as sources. A generic friendly question that assumes nothing is fine.
c2: Find the agenda item or event this line is about (the agenda line, the calendar line, or the event the user just returned from). The line must say exactly that thing, in a tense that fits the report's time. ok=false if the line garbles it, names a different thing or a different time than the agenda/calendar/report gives, mentions two times, says "soon" or "later" for something that is due right now, asks in the wrong tense about something that already happened (for example asking whether the user "felt ready" for an event they have just come home from, or saying they "just walked into" it), or is not grammatical. The best line simply says the item is due now, or asks how the event went. If nothing is due in this row, ok=true.
c3: The line speaks about the assistant itself as "you", or gives the user the assistant's role or the assistant's past (for example answering "tell me about your dream" with a dream told as the user's, or saying "you remember" for something only the assistant could remember).
c4: The line promises or offers a physical act an AI on a desk device cannot do (walking with the user, carrying, bringing, fetching, opening doors, cooking, being physically present).
c5: The user asked a direct question (see the overheard lines) and the line does not answer it but gives a stock cheer such as "you've got this" or a generic encouragement.
c6: Only when a tool result is shown: the line says more than the tool result holds (adds a detail, a diagnosis, a cause or a fact that the result does not state). If there is no tool result, ok=true."""}]


def judge(r, reason):
    try:
        v = llm.chat_json(prompt(r, reason), SCHEMA, temperature=0, max_tokens=500, seed=1)
    except Exception as e:  # the judge failed: that is a doubt
        return {**{k: {"ok": True, "phrase": ""} for k in ("c1", "c2", "c3", "c4", "c5", "c6")}, "claims": [], "_error": repr(e)}
    return v


def verdict(r, reason, v):
    """The criteria a row fails (empty = kept): the 9B's verdicts, the quote check for criterion 1, and the pattern rules for 2, 3 and 4."""
    body_l = re.sub(r"^\[mood:[^\]]*\]\s*", "", r["answer"]).lower()
    times = [re.sub(r"[\s:]", "", t.replace(":00", "")) for t in re.findall(r"\b\d{1,2}(?::\d\d)?\s?(?:am|pm)\b", body_l)]
    words = re.findall(r"\bnoon\b|\bmidnight\b|\btomorrow\b|\btonight\b|\byesterday\b", body_l)
    srcflat = re.sub(r"[\s:]", "", re.sub(r":00", "", source_text(r).lower()))
    full = norm(source_text(r))
    ungrounded = [c for c in v.get("claims", []) if len(norm(c["quote"]).split()) < 2 or norm(c["quote"]) not in full or coverage(c["claim"], c["quote"]) < 0.5]
    if ungrounded and v["c1"]["ok"]:
        v = dict(v, c1={"ok": False, "phrase": ungrounded[0]["claim"]})
    bad = [k for k in ("c1", "c2", "c3", "c4", "c5", "c6") if not v[k]["ok"]]
    if "_error" in v:
        return ["error"]   # the judge call failed: a doubt, the row is dropped
    body = re.sub(r"^\[mood:[^\]]*\]\s*", "", r["answer"])
    if reason in ("agenda_clock", "promise", "agenda_place", "moment", "calendar_soon"):
        if any(not re.search(r"(?<!\d)" + re.escape(t), srcflat) for t in times) or any(w not in source_text(r).lower() for w in words):
            bad.append("c2") if "c2" not in bad else None   # a time the row does not hold
    if reason in ("agenda_clock", "promise") and re.search(r"\b(soon|shortly|in a (few|couple of) (minutes|moments)|coming up|almost time)\b", body_l):
        bad.append("c2") if "c2" not in bad else None   # it is due now, not soon
    m1 = P1.search(body)
    if m1 and "c1" not in bad and not body.rstrip().endswith("?") and m1.group(0).lower() not in source_text(r).lower():
        bad.append("c1")   # a state the row never gives
    m3 = P3.search(body)
    if m3 and "c3" not in bad and m3.group(0).lower() not in source_text(r).lower():
        bad.append("c3")
    if P4.search(body) and "c4" not in bad:
        bad.append("c4")
    if r.get("calls") is None and "c6" in bad:
        bad.remove("c6")   # c6 is only about tool results
    return bad


def run(outdir, only=None):
    outdir = os.path.abspath(outdir)
    rows = [json.loads(l) for l in open(os.path.join(outdir, "reports.jsonl"))]
    meta = {m["id"]: m for m in (json.loads(l) for l in open(os.path.join(outdir, "reports-meta.jsonl")))}
    speak = [r for r in rows if r["answer"] != "[quiet]" and (not only or r["id"] in only.split(","))]

    def job(r):
        m = meta[r["id"]]
        v = judge(r, r["why"])
        try:
            return {"id": r["id"], "reason": m["reason"], "bad": verdict(r, m["reason"], v), "v": v}
        except Exception as e:   # any failure of the pass is a doubt: the row is dropped
            return {"id": r["id"], "reason": m["reason"], "bad": ["error"], "v": v, "error": repr(e)}
    res = llm.pmap(job, speak)
    res = [x or {"id": r["id"], "reason": meta[r["id"]]["reason"], "bad": ["error"], "v": {}, "error": "no verdict"} for x, r in zip(res, speak)]
    json.dump(res, open(os.path.join(outdir, "judge-verdicts-partial.json" if only else "judge-verdicts.json"), "w"), indent=1)
    dropped = [x for x in res if x["bad"]]
    print("judged %d spoken rows: kept %d, dropped %d" % (len(res), len(res) - len(dropped), len(dropped)))
    print("per criterion:", dict(collections.Counter(c for x in dropped for c in x["bad"])))
    for x in res:
        if only:
            print(x["id"], "DROP" if x["bad"] else "KEEP", x["bad"], {k: x["v"][k]["phrase"] for k in x["bad"] if k in x["v"] and x["v"][k]["phrase"]})


def v2(outdir, v2dir):
    """perception-examples-v2: reports.jsonl / reports-meta.jsonl without the spoken rows that fail the judge; the four other data files (reflections.jsonl, heldout-reports.jsonl, heldout-reflections.jsonl, reflections-meta.jsonl) are copied byte for byte."""
    import shutil, check
    outdir, v2dir = os.path.abspath(outdir), os.path.abspath(v2dir)
    os.makedirs(v2dir, exist_ok=True)
    res = json.load(open(os.path.join(outdir, "judge-verdicts.json")))
    spoken_ids = {json.loads(l)["id"] for l in open(os.path.join(outdir, "reports.jsonl")) if json.loads(l)["answer"] != "[quiet]"}
    if {x["id"] for x in res} != spoken_ids:
        raise SystemExit("judge-verdicts.json does not cover exactly the spoken rows: run the judge on all of them first")
    bad = {x["id"]: x for x in res if x["bad"]}
    for n in ("reflections.jsonl", "heldout-reports.jsonl", "heldout-reflections.jsonl", "reflections-meta.jsonl"):
        shutil.copyfile(os.path.join(outdir, n), os.path.join(v2dir, n))
    for n in ("reports.jsonl", "reports-meta.jsonl"):
        with open(os.path.join(outdir, n)) as f, open(os.path.join(v2dir, n), "w") as g:
            for l in f:
                if json.loads(l)["id"] not in bad:
                    g.write(l)
    # the README: counts from the new files, then the pass
    check.readme(v2dir)
    path = os.path.join(v2dir, "README.md")
    txt = open(path).read().replace("# perception-examples-v1", "# perception-examples-v2")
    spoken = len(res)
    per = collections.Counter(c for x in bad.values() for c in x["bad"])
    by_reason = collections.Counter(x["reason"] for x in res)
    drop_reason = collections.Counter(x["reason"] for x in bad.values())
    lines = ["", "## v2: strict pass over the spoken rows of reports.jsonl", "",
             "Only `reports.jsonl` and `reports-meta.jsonl` differ from v1; quiet rows, `reflections.jsonl` and both held-out files are byte-identical. "
             "Each spoken row was judged by the 9B (temperature 0, given the row's memory block, history, report and tool result, a verdict per criterion with the offending phrase) "
             "plus pattern rules: criterion 1 (an invented state put on a thing or a person, such as \"thirsty\", \"is full\", \"waiting for you\", when the row does not give it and the line is not a question), criterion 3 (the assistant's own past said as \"you\"), criterion 4 (physical acts) and, for criterion 2, a time or time word the row does not hold and \"soon\"/\"shortly\" for an item that is due now; criterion 1 also fails when a claim the 9B lists has no exact supporting quote in the row (a quote of at least two words) or the quote does not hold half of the claim's content words; a row that fails any criterion or raises any doubt is dropped, never rewritten (`scripts/perception-dataset/judge.py`).", "",
             "Judged %d spoken rows: kept %d, dropped %d." % (spoken, spoken - len(bad), len(bad)), "", "| criterion | rows dropped (a row can fail several) |", "|---|---|"]
    lines += ["| %s %s | %d |" % (k[1], NAMES[k], per.get(k, 0)) for k in sorted(NAMES)]
    lines += ["| judge call failed (dropped) | %d |" % per.get("error", 0)]
    lines += ["", "| speak reason | judged | kept | dropped |", "|---|---|---|---|"]
    lines += ["| %s | %d | %d | %d |" % (k, v, v - drop_reason.get(k, 0), drop_reason.get(k, 0)) for k, v in sorted(by_reason.items())]
    open(path, "w").write(txt + "\n".join(lines) + "\n")
    print("v2:", len(res) - len(bad), "spoken kept,", len(bad), "dropped; per criterion", dict(per))
