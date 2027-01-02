"""Stage `reflect`: the 9B drafts each reflection output from the app's own rendered input with ReflectionPrompt.systemPrompt exactly, at
temperature 0. A draft is parsed like ReflectionPrompt.parse (first `{` to last `}`), its conditions are written as dates and clock times,
and it is kept only when it passes validate.check_reflection and what the scene needs (a reminder asked for is there, a finished item is gone, an
unchanged agenda is unchanged). A draft that fails is sampled again, then made valid by rule (invalid facts, questions and intentions are removed, relative days written as dates, the agenda applied); one that still fails is dropped."""
import datetime as dt, json, os, re, sys
import llm
from pools import weekday
from validate import check_reflection, when_ok, FACT_BAD, VAGUE, PROBE

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
SYSTEM = open(os.path.join(ROOT, "VolocalTests", "Resources", "reflection-prompt.txt")).read().strip()
WD = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]


def parse(text):
    a, b = text.find("{"), text.rfind("}")
    if a < 0 or b < a:
        return None
    try:
        o = json.loads(text[a:b + 1])
    except Exception:
        return None
    return o if isinstance(o, dict) and isinstance(o.get("intentions"), list) else None


def norm_when(w, now):
    """Write a relative day as `Weekday YYYY-MM-DD` and a clock time as `h:mm am`."""
    def day(d):
        return "%s %s" % (weekday(d), d.strftime("%Y-%m-%d"))
    w = re.sub(r"\btomorrow\b", day(now + dt.timedelta(days=1)), w, flags=re.I)
    w = re.sub(r"\btoday\b", day(now), w, flags=re.I)
    for i in range(8):
        for k, name in enumerate(WD):
            m = re.search(r"\b(on |this |next )?%s\b(?! 20\d\d)" % name, w, flags=re.I)
            if m:
                delta = (k - now.weekday()) % 7 or 7
                w = w[:m.start()] + day(now + dt.timedelta(days=delta)) + w[m.end():]
                break
        else:
            break
    def clock(m):
        h, mi, ap = int(m.group(1)), int(m.group(2) or 0), m.group(3).lower()
        return "%d:%02d %s" % (h, mi, ap)
    w = re.sub(r"\b(\d{1,2})(?::(\d\d))?\s*(am|pm|AM|PM)\b", clock, w)
    if re.search(r"\b20\d\d-\d\d-\d\d\b", w) and re.search(r"\d:\d\d (am|pm)", w) and " around " not in w and " at " in w:
        w = w.replace(" at ", " around ", 1)
    return w.strip()


def key(s):
    return re.sub(r"[^a-z0-9 ]", "", s.lower()).strip()


def hits(text, kw):
    t = text.lower()
    return sum(1 for k in kw if k in t)


FACTS_SCHEMA = {"type": "object", "properties": {"facts": {"type": "array", "items": {"type": "string"}}}, "required": ["facts"], "additionalProperties": False}


def first_person(facts, name):
    """The 9B rewrites facts it wrote about the user in the third person into the user's own words (temperature 0)."""
    bad = [x for x in facts if isinstance(x, str) and (FACT_BAD.search(x.strip()) or (name and re.match(r"^%s\b" % re.escape(name), x.strip())))]
    if not bad:
        return facts
    try:
        d = llm.chat_json([{"role": "system", "content": "You rewrite notes about a person into what that person would say about themselves. Reply with JSON only."},
                           {"role": "user", "content": "Rewrite each fact in the first person, in the person's own plain words, keeping its meaning and dropping the person's name. One fact per item, same order.\n" + json.dumps(bad)}],
                          FACTS_SCHEMA, temperature=0, max_tokens=400, seed=5)["facts"]
    except Exception:
        return [x for x in facts if x not in bad]
    fixed = dict(zip(bad, d)) if len(d) == len(bad) else {}
    return [fixed.get(x, x) if x in bad else x for x in facts]


def sanitize(o, f, now):
    """The draft as the final object: three keys, conditions normalised; invalid facts, questions and intentions are dropped."""
    ints = []
    for i in o.get("intentions", []):
        if not isinstance(i, dict) or not isinstance(i.get("what"), str) or not isinstance(i.get("when"), str):
            continue
        i2 = {"what": i["what"].strip(), "when": norm_when(i["when"].strip(), now), "why": str(i.get("why") or "").strip() or "it matters to the user"}
        if i2["what"] and when_ok(i2["when"], now) and not PROBE.search(json.dumps(i2)):
            ints.append(i2)
    known = {key(x) for x in f["facts"]}
    facts = []
    for x in o.get("facts", []) if isinstance(o.get("facts"), list) else []:
        if isinstance(x, str) and x.strip() and not FACT_BAD.search(x.strip()) and not (f["name"] and re.search(r"\b%s\b" % re.escape(f["name"]), x.strip())) \
                and len(x.split()) <= 22 and key(x) not in known and key(x) not in {key(y) for y in facts} and not PROBE.search(x):
            facts.append(x.strip())
    qs = [x.strip() for x in o.get("questions_i_am_curious_about", []) if isinstance(x, str) and x.strip() and len(x.split()) <= 25 and not PROBE.search(x)] if isinstance(o.get("questions_i_am_curious_about"), list) else []
    return {"intentions": ints[:6], "facts": facts[:6], "questions_i_am_curious_about": qs[:4]}


def apply_agenda(out, f):
    """Items of the agenda the scene keeps stay exactly as they were; a finished item is gone."""
    dones = ([f["expect"]["complete"]] if "complete" in f["expect"] else []) + f["expect"].get("completes", [])

    def finished(text):
        return any(hits(text, d["kw"]) >= min(2, len(d["kw"])) for d in dones)
    kept = []
    for a in f["agenda"]:
        if finished(a["what"]):
            continue
        kept.append(a)
    ints = []
    for i in out["intentions"]:
        match = next((a for a in kept if key(a["what"]) == key(i["what"]) or (hits(i["what"], a["what"].lower().split()[2:]) >= 2 and key(a["when"]) == key(i["when"]))), None)
        if match:
            continue
        if finished(i["what"]):
            continue
        ints.append(i)
    return {**out, "intentions": ([{"what": a["what"], "when": a["when"], "why": a["why"]} for a in kept] + ints)[:6]}


def expect_ok(out, f):
    e, ints = f["expect"], out["intentions"]
    if "reminder" in e:
        r = e["reminder"]
        if not any(hits(i["what"], r["kw"]) >= 1 and r["date"] in i["when"] for i in ints):
            return "the reminder asked for is missing"
    if "fact" in e and not any(hits(x, e["fact"]["kw"]) >= 1 for x in out["facts"]):
        return "the fact told is missing"
    if "empty" in e and (ints or out["facts"] or out["questions_i_am_curious_about"]):
        return "should be empty"
    if "keep" in e:
        if {(key(i["what"]), key(i["when"])) for i in ints} != {(key(a["what"]), key(a["when"])) for a in f["agenda"]}:
            return "agenda changed"
    return None


def draft(f, text, seeds):
    now = dt.datetime.strptime(f["now"], "%Y-%m-%d %H:%M")
    why = "no valid draft"
    for n, (temp, seed) in enumerate(seeds):
        raw = llm.chat([{"role": "system", "content": SYSTEM}, {"role": "user", "content": text}], temperature=temp, max_tokens=900, seed=seed)
        o = parse(raw)
        if not o:
            why = "not json"
            continue
        reworded = False
        if isinstance(o.get("facts"), list):
            fixed = first_person(o["facts"], f["name"])
            reworded = fixed != o["facts"]
            o = dict(o, facts=fixed)
        san = sanitize(o, f, now)
        edited = reworded or any(len(o.get(k) or []) != len(san[k]) for k in ("intentions", "facts", "questions_i_am_curious_about") if isinstance(o.get(k), list)) or \
            [i.get("when") for i in o["intentions"] if isinstance(i, dict)] != [i["when"] for i in san["intentions"]]
        out = apply_agenda(san, f)
        if f["expect"].get("empty"):
            edited = edited or bool(out["intentions"] or out["facts"] or out["questions_i_am_curious_about"])
            out = {"intentions": [], "facts": [], "questions_i_am_curious_about": []}
        why = expect_ok(out, f) or check_reflection(out, f["name"], f["facts"], now)
        if why is None:
            return out, (n, edited)
    return None, why


def run(workdir):
    workdir = os.path.abspath(workdir)
    metas = json.load(open(os.path.join(workdir, "reflections.json")))
    rendered = {r["id"]: r["input"] for r in json.load(open(os.path.join(workdir, "rendered.json")))["reflections"]}
    seeds = [(0, 11)] + [(0.5, 100 + i) for i in range(6)] + [(0.8, 200 + i) for i in range(4)]

    def job(f):
        out, n = draft(f, rendered[f["id"]], seeds)
        if out is None:
            print("DROPPED", f["id"], f["kind"], n, flush=True)
            return None
        return {"id": f["id"], "input": rendered[f["id"]], "output": out, "attempt": n[0], "edited": n[1], "kind": f["kind"], "split": f["split"]}
    res = [r for r in llm.pmap(job, metas) if r]
    json.dump(res, open(os.path.join(workdir, "reflections-final.json"), "w"), indent=1)
    print("reflections: %d of %d kept; first-draft (temperature 0) %d" % (len(res), len(metas), sum(1 for r in res if r["attempt"] == 0)))
