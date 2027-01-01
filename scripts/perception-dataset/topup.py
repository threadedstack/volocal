"""Stage `topup`: NEW spoken rows for the reasons the v2 judge left thin. The asks are answerable from the row alone (the time, the date, how long since the
last exchange, the calendar line, the weather line, the battery, a sum, a word, a yes/no about the phone), and the writer is told to say only what the row
holds. Labels come from the plan; reports come from the Swift renderer; the validators and the judge are the ones of v2, unchanged."""
import datetime as dt, json, os, random, re, sys
from pools import *
from texts import *
import scenes as S

STYLE = {
    "addressed_clear": "Answer exactly what was asked, using only the facts given above (or the word asked for). One short sentence, then stop. Add no advice, no opinion, no extra detail.",
    "addressed_name": "Answer exactly what was asked, using only the facts given above (or the word asked for). One short sentence, then stop. Add no advice, no opinion, no extra detail.",
    "addressed_other": "Answer exactly what was asked, using only the facts given above (or the word asked for). One short sentence, then stop. Add no advice, no opinion, no extra detail.",
    "addressed_look": "Say only what the camera result says, in one short sentence, and stop. Do not add a detail, a guess, a use, a feeling or advice.",
    "addressed_memory": "Say only what the search result says, in one short sentence, and stop. Do not add a detail, a guess or a feeling.",
    "calendar_soon": "Say only the event's name, its time and how many minutes away it is, in one short sentence. Nothing else: no advice, no 'head out', no 'soon'.",
    "curious": "Ask ONE plain question about the topic named above and nothing else. Do not compliment, guess, or say what the user feels, where they are or what they are doing now.",
    "glance_hobby": "Ask ONE plain question about what the camera shows, using only the words of the camera description given above. Do not compliment and do not add any detail that is not in the description.",
    "glance_notable": "Ask ONE plain question about what the camera shows, using only the words of the camera description given above. Do not compliment and do not add any detail that is not in the description.",
    "moment": "Say only the one thing named above (for example ask how they slept), in one short sentence. Do not say where the user is or what they are doing.",
}
WORDS = ["tired", "happy", "big", "quick", "angry", "tasty", "small", "shiny", "quiet", "brave"]


def ask_for(u, c, s, r):
    """(line, focus, must, senses override) for an ask the row can answer by itself."""
    now = s["now"]
    kind = r.choice(["time", "time", "date", "since", "calendar", "weather", "battery", "sum", "sum", "word", "charging", "home"])
    ov = {}
    if kind == "time":
        return r.choice(["what time is it?", "what's the time?", "can you tell me the time?"]), f"The user asked the time. It is {clock_of(now)}. Tell them.", [clock_of(now).split(" ")[0]], ov
    if kind == "date":
        d = now.strftime("%Y-%m-%d")
        return r.choice(["what day is it today?", "what's today's date?", "which day of the week is it?"]), f"The user asked the day or date. It is {weekday(now)} {d}. Tell them.", [weekday(now).lower()], ov
    if kind == "since":
        mins = r.randint(25, 400)
        s["last"] = now - dt.timedelta(minutes=mins)
        el = S_elapsed(mins)
        return r.choice(["how long since we last talked?", "when did we last chat?", "how long has it been since we spoke?"]), f"The user asked how long since you last talked. It was {el} ago. Tell them.", [], ov
    if kind == "calendar":
        if r.random() < 0.5:
            n = r.randint(40, 200)
            t = now + dt.timedelta(minutes=n)
            ov["calendar"] = f"next: {clock_of(t)} {c['title']}, in {n} min"
            return r.choice(["what's on my calendar?", "what do I have coming up today?", "do I have anything on today?"]), f"The user asked what is on their calendar. The calendar says: {c['title']} at {clock_of(t)}, in {n} minutes. Tell them.", keywords(c["title"]), ov
        ov["calendar"] = "nothing today"
        return r.choice(["what's on my calendar?", "do I have anything on today?"]), "The user asked what is on their calendar. The calendar says nothing today. Tell them.", ["nothing", "no "], ov
    if kind == "weather":
        return r.choice(["what's the weather like?", "how's the weather out there?", "is it nice outside?"]), "The user asked about the weather. Use the weather line of the report: {W}.", ["__weather__"], ov
    if kind == "battery":
        b = r.randint(12, 96)
        ov["phone"] = f"screen {r.choice(['on', 'off'])}, battery {b} %"
        return r.choice(["how's my phone battery?", "how much battery do I have?"]), f"The user asked about their phone battery. It is at {b} percent. Tell them.", [str(b)], ov
    if kind == "charging":
        ch = r.random() < 0.5
        b = r.randint(12, 96)
        ov["phone"] = f"screen off, {'charging, ' if ch else ''}battery {b} %"
        return r.choice(["is my phone charging?", "is my phone plugged in?"]), f"The user asked if their phone is charging. It is {'charging' if ch else 'not charging'}, at {b} percent. Tell them yes or no.", ["charging", "plugged"] if ch else ["not", "isn't", "no "], ov
    if kind == "home":
        ago = r.randint(35, 500)
        t = now - dt.timedelta(minutes=ago)
        if t.date() == now.date():
            ov["location"] = "home since " + clock_of(t)
            return r.choice(["how long have I been home?", "when did I get home?"]), f"The user asked when they got home. The report says home since {clock_of(t)}. Tell them.", [clock_of(t).split(" ")[0]], ov
    if kind == "word":
        w = r.choice(WORDS)
        return f"give me another word for {w}.", f"The user asked for another word for '{w}'. Give one good synonym in one short sentence.", [], ov
    a, b = r.randint(12, 48), r.randint(3, 9)
    op = r.choice(["times", "plus", "minus", "percent"])
    if op == "times":
        return f"what's {a} times {b}?", f"The user asked what {a} times {b} is. It is {a * b}. Tell them.", [str(a * b)], ov
    if op == "plus":
        return f"what's {a} plus {b}?", f"The user asked what {a} plus {b} is. It is {a + b}. Tell them.", [str(a + b)], ov
    if op == "minus":
        return f"what's {a} minus {b}?", f"The user asked what {a} minus {b} is. It is {a - b}. Tell them.", [str(a - b)], ov
    x = r.choice([40, 60, 80, 120, 200])
    return f"what's ten percent of {x}?", f"The user asked what ten percent of {x} is. It is {x // 10}. Tell them.", [str(x // 10)], ov


def S_elapsed(mins):
    h, m = divmod(mins, 60)
    return (f"{h} h {m} min" if h and m else (f"{h} h" if h else f"{m} min"))


def keywords(t):
    return S.keywords(t)


def r_ask(u, c, mode):
    s = S.new(u, c)
    s["acts"] = []
    r = rr(c, "ask")
    if mode == "name":
        if not u["nick"]:
            raise ValueError("no nick")
        if not any(f.endswith(u["nick"]) for f in s["mem"]["facts"]):
            s["mem"]["facts"].append("I call you %s" % u["nick"])
    line, focus, must, ov = ask_for(u, c, s, r)
    if ov:
        S.make_senses(u, c, s, **ov)
    if "__weather__" in must:
        w = dict(s["senses"]).get("weather")
        if not w:
            S.make_senses(u, c, s, weather="%d °%s, clear" % (12, s["unit"]))
            w = dict(s["senses"])["weather"]
        focus = focus.replace("{W}", w)
        must = [w.split(", ")[1].split(" ")[0].lower()] if ", " in w else []
    if mode == "name":
        text = f"Hey {u['nick']}, {line}"
    elif mode == "other":
        S.over(s, 3, "someone else", c["other_says"])
        S.sense(s, "sound", "two voices")
        text = "Hey, " + line
    else:
        text = "Hey, " + line
    S.over(s, 1, s["ul"], text)
    S.calm(s, c, glance_prob=.4)
    why = {"name": "said to it by name", "clear": "said clearly to it", "other": "someone told the user to ask it, and the user did"}[mode]
    return S.set_(s, "speak", "addressed_" + mode, f"something said to it that needs an answer ({why}), answerable from the row: {text}", f"The user just said to you: \"{text}\" {focus}", moods=S.MOOD_BY["addressed"], must=must)


def rr(c, k):
    return S.rr(c, k)


BUILD = {
    "addressed_clear": lambda u, c: r_ask(u, c, "clear"), "addressed_name": lambda u, c: r_ask(u, c, "name"), "addressed_other": lambda u, c: r_ask(u, c, "other"),
    "addressed_look": S.r_addr_look, "addressed_memory": S.r_addr_memory, "calendar_soon": S.r_calendar_soon, "curious": S.r_curious,
    "glance_hobby": S.r_glance_hobby, "glance_notable": S.r_glance_notable, "moment": S.r_moment,
}
TOD = {"moment": "morning", "curious": "evening"}


def run(profiles_path, outdir, spec):
    """spec: reason=count,... (candidates to plan per reason)."""
    users = [u for u in json.load(open(profiles_path)) if not u["heldout"]]
    os.makedirs(outdir, exist_ok=True)
    want = {k: int(v) for k, v in (x.split("=") for x in spec.split(","))}
    rng = random.Random(555)
    sc = []
    for reason, n in want.items():
        made = 0
        tries = 0
        while made < n and tries < n * 40:
            tries += 1
            u = rng.choice(users)
            c = S.draw(u, "t-%s-%d" % (reason, tries), TOD.get(reason, "day"))
            try:
                s = BUILD[reason](u, c)
            except ValueError:
                continue
            if not S.ok_scene(s):
                continue
            s["pair"], s["family"] = None, "topup_" + reason
            sc.append(s)
            made += 1
    rng.shuffle(sc)
    reports, mems, meta = [], [], []
    for i, s in enumerate(sc):
        s["id"] = "t-%04d" % (i + 1)
        s["split"] = "train"
        s["after"] = s["label"] == "speak" and s["call"] is None and rng.random() < 0.2
        rs, mem = S.specs_for(s, s["id"])
        reports += rs
        mems.append(mem)
        meta.append({k: s[k] for k in ("id", "uid", "name", "split", "label", "reason", "why", "focus", "moods", "must_any", "call", "after", "pair", "family", "rules", "hist")}
                    | {"kept": [kr["answer"] for kr in s["reports"]], "now": S.ts(s["now"]), "mem_spec": mem["memory"], "style": STYLE.get(s["reason"], "")})
    json.dump({"reports": reports, "memories": mems, "reflections": []}, open(os.path.join(outdir, "specs.json"), "w"))
    json.dump(meta, open(os.path.join(outdir, "scenes.json"), "w"))
    json.dump([], open(os.path.join(outdir, "reflections.json"), "w"))
    json.dump([], open(os.path.join(outdir, "reflections-final.json"), "w"))
    import collections
    print("topup scenes:", len(sc), dict(collections.Counter(s["reason"] for s in sc)))


def v3(v2dir, newdir, v3dir):
    """perception-examples-v3: every v2 row unchanged, plus the new spoken rows the v2 judge keeps; other files byte-identical."""
    import collections, shutil, check, judge
    v2dir, newdir, v3dir = (os.path.abspath(x) for x in (v2dir, newdir, v3dir))
    os.makedirs(v3dir, exist_ok=True)
    for n in ("reflections.jsonl", "heldout-reports.jsonl", "heldout-reflections.jsonl", "reflections-meta.jsonl"):
        shutil.copyfile(os.path.join(v2dir, n), os.path.join(v3dir, n))
    res = json.load(open(os.path.join(newdir, "judge-verdicts.json")))
    meta_new = {json.loads(l)["id"]: json.loads(l)["reason"] for l in open(os.path.join(newdir, "reports-meta.jsonl"))}
    spoken = {json.loads(l)["id"] for l in open(os.path.join(newdir, "reports.jsonl"))}
    if {x["id"] for x in res} != spoken:
        raise SystemExit("judge-verdicts.json does not cover exactly the new spoken rows")
    bad = {x["id"]: x for x in res if x["bad"]}
    # a "how long have I been home?" ask was paired with a clock time (the row holds only "home since H:MM"): not answerable from the row as asked
    for l in open(os.path.join(newdir, "reports.jsonl")):
        r = json.loads(l)
        if "how long have i been home" in r["report"].split("Last glance")[0].lower() and r["id"] not in bad:
            bad[r["id"]] = {"id": r["id"], "reason": meta_new[r["id"]], "bad": ["ask"]}
    for n in ("reports.jsonl", "reports-meta.jsonl"):
        shutil.copyfile(os.path.join(v2dir, n), os.path.join(v3dir, n))
        with open(os.path.join(newdir, n)) as f, open(os.path.join(v3dir, n), "a") as g:
            for l in f:
                if json.loads(l)["id"] not in bad:
                    g.write(l if l.endswith("\n") else l + "\n")
    check.readme(v3dir)
    path = os.path.join(v3dir, "README.md")
    txt = open(path).read().replace("# perception-examples-v1", "# perception-examples-v3")
    v2txt = open(os.path.join(v2dir, "README.md")).read()
    v2sec = v2txt[v2txt.index("## v2: strict pass"):]
    meta2 = {json.loads(l)["id"]: json.loads(l) for l in open(os.path.join(v2dir, "reports-meta.jsonl"))}
    before = collections.Counter(meta2[json.loads(l)["id"]]["reason"] for l in open(os.path.join(v2dir, "reports.jsonl")) if json.loads(l)["answer"] != "[quiet]")
    judged = collections.Counter(x["reason"] for x in res)
    dropped = collections.Counter(x["reason"] for x in bad.values())
    after = before + (judged - dropped)
    per = collections.Counter(c for x in bad.values() for c in x["bad"])
    asked = per.pop("ask", 0)
    errors = per.pop("error", 0)
    targets = {"addressed_clear": 60, "addressed_name": 60, "addressed_other": 60, "addressed_look": 40, "addressed_memory": 40, "calendar_soon": 25, "curious": 25,
               "glance_hobby": 25, "glance_notable": 25, "moment": 25}
    short = {k: (after[k], t) for k, t in targets.items() if after[k] < t}
    lines = ["", "## v3: top-up of thin spoken reasons", "",
             "Every v2 row is unchanged; `reflections.jsonl`, both held-out files and `reflections-meta.jsonl` are byte-identical to v2. %d new spoken rows were written for the reasons the v2 judge left thin "
             "(asks the row can answer by itself: the time, the date, how long since the last exchange, the calendar, the weather, the battery, whether the phone is charging, when they got home, a sum, a word; "
             "look and memory rows restate the tool result; glance, curious and moment rows ask one plain question about the one thing the row holds) and run through the same judge and validators as v2 "
             "(`scripts/perception-dataset/topup.py`, `judge.py`): %d kept, %d dropped (criteria 1 to 6: %s, a row can fail several; judge call failed: %d; dropped because the ask 'how long have I been home?' "
             "cannot be answered from the row: %d). No quiet rows were added. %s Not in this top-up: a yes/no ask about a fact in the memory block (the yes/no asks are about the phone), "
             "and the weather check accepts the first word of the weather condition only." % (
                 len(res), len(res) - len(bad), len(bad), ", ".join("%s %d" % (k[1], per.get(k, 0)) for k in sorted(judge.NAMES)), errors, asked,
                 ("Targets not reached: " + ", ".join("%s %d of %d" % (k, a, t) for k, (a, t) in short.items()) + ".") if short else "Every target count was reached."), "",
             "| speak reason | kept in v2 | new rows judged | new rows dropped | kept in v3 |", "|---|---|---|---|---|"]
    lines += ["| %s | %d | %d | %d | %d |" % (k, before.get(k, 0), judged.get(k, 0), dropped.get(k, 0), after[k]) for k in sorted(set(before) | set(judged))]
    open(path, "w").write(txt + "\n".join(lines) + "\n\n" + v2sec)
    print("v3 spoken kept per reason:", dict(after)); print("short of target:", short)
