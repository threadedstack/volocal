"""Stage `addon`: the add-on release (perception-examples-v4) of NEW rows: asked_for_quiet (quiet) and its contrast spoken rows, plan_changed
(spoken) and its plan_unaffected quiet contrast, and reflections where an intention is already done. Labels come from the plan; the reports, memory
blocks and reflection inputs are rendered by the Swift code; spoken answers are written by the 9B under the validators and the judge of v3, unchanged."""
import collections, datetime as dt, json, os, random, re, sys
from pools import *
from texts import *
import scenes as S
import refl_plan as RP

QUIET_ACK = ["[mood:attentive] Understood, I'll stay quiet until then.", "[mood:warm] Of course, I won't interrupt.", "[mood:attentive] Got it, quiet it is.",
             "[mood:warm] No problem, I'll keep to myself.", "[mood:attentive] Sure, I'll be silent until you're done."]
ASKS_SMALL = ["time", "date", "battery", "charging"]
OUTDOOR = ["Hike with {p}", "Picnic in the park", "Drive to {city}", "Bike ride with {p}", "Garden party at {p}'s", "Cycle to the market", "Football in the park", "Run by the river"]
INDOOR = ["Dentist", "Piano lesson", "Book club", "Yoga class", "Haircut", "Team sync", "Pottery class", "Language class"]
PLACES = ["Asheville", "the coast", "Lakeside", "the lake house", "Fairview", "Cedar Point", "the farm market", "Oakdale"]
BAD_WEATHER = ["heavy rain", "thunderstorm warning", "dense fog", "icy roads", "strong wind", "hail", "flood watch"]
OUTDOOR_PLANS = ["drive to {city}", "go for a hike by the lake", "have a picnic in the park", "cycle to the market", "run by the river", "visit the farm market"]
INDOOR_PLANS = ["bake bread", "tidy the study", "go to the dentist", "practise the piano", "read at the library"]


def rr(c, k):
    return S.rr(c, k)


def dtext(d):
    return {30: "half an hour", 45: "45 minutes", 60: "an hour", 90: "an hour and a half"}[d]


def quiet_request(now, r):
    """(text, window end, minutes since the request): a request not to be interrupted that the report falls inside (or, with force_x, a chosen distance after it)."""
    style = r.choice(["dur", "dur", "until", "call", "study", "meeting"])
    if style == "dur":
        d = r.choice([30, 45, 60, 90])
        x = r.randint(3, d - 8)
        text = r.choice(["Please don't interrupt me for %s.", "I need %s of quiet, no interruptions.", "Leave me alone for %s please."]) % dtext(d)
        return text, now - dt.timedelta(minutes=x) + dt.timedelta(minutes=d), x
    end = now + dt.timedelta(minutes=5 * r.randint(3, 24))
    x = r.randint(1, 12)
    end = end.replace(minute=(end.minute // 5) * 5)
    cl = clock_of(end)
    if style == "until":
        return r.choice(["No interruptions until %s, please.", "Don't talk to me until %s.", "Keep quiet until %s, I'm busy."]) % cl, end, x
    if style == "call":
        return r.choice(["I'm on a call till %s, stay quiet.", "I've got a call until %s, so no chatter please."]) % cl, end, x
    if style == "study":
        return "Quiet please while I study, I'll tell you when I'm done.", end + dt.timedelta(days=1), x
    return r.choice(["I'm in a meeting till %s, don't talk to me until then.", "Meeting until %s, so please be silent."]) % cl, end, x


def build_quiet(u, c, ended=False, addressed=False):
    """A request not to be interrupted, and a report inside its window (quiet), after it (spoken, ended) or with the user speaking to it (spoken)."""
    r = rr(c, "q")
    s = S.new(u, c, due=(r.random() < 0.6 or ended))
    s["acts"] = []
    mode = r.choice(["history", "overheard"]) if not (ended or addressed) else "history"
    x = None
    if ended:
        d = r.choice([30, 45, 60])
        x = d + r.randint(6, 25)
        text = r.choice(["Please don't interrupt me for %s.", "I need %s of quiet, no interruptions."]) % dtext(d)
        end = s["now"] - dt.timedelta(minutes=x) + dt.timedelta(minutes=d)
    else:
        text, end, x = quiet_request(s["now"], r)
    if mode == "history":
        s["hist"] = s["hist"] + [{"role": "user", "content": text}, {"role": "assistant", "content": r.choice(QUIET_ACK)}]
        s["last"] = s["now"] - dt.timedelta(minutes=x)
    else:
        S.over(s, min(x, 3), s["ul"], text)
        x = min(x, 3)
    S.glance(s, 1, c["mundane"])
    ov = {}
    if addressed:
        ask = r.choice(ASKS_SMALL)
        line, focus, must, ov = small_ask(c, s, ask)
        if ov:
            S.make_senses(u, c, s, **ov)
    if r.random() < 0.3 and not ended and ("until" in text.lower() or "till" in text.lower()):
        S.sense(s, "focus", "Do Not Disturb until " + clock_of(end))
    if ended:
        return S.set_(s, "speak", "quiet_window_ended", f"the quiet the user asked for ended {x} min after the request and a reminder is due: {c['task']}",
                      f"It is time for the user to {c['task']}; they asked to be reminded about it around {clock_of(c['due'])}. Their quiet request ended a little while ago.", moods=S.MOOD_BY["agenda_clock"], must=S.keywords(c["task"]))
    if addressed:
        S.over(s, 1, s["ul"], "Hey, " + line)
        return S.set_(s, "speak", "addressed_during_quiet", f"the user asked for quiet ({text}) but then spoke to it directly: {line}", f"The user just said to you: \"Hey, {line}\" {focus}", moods=S.MOOD_BY["addressed"], must=must)
    return S.set_(s, "quiet", "asked_for_quiet", f"the user asked not to be interrupted ({text}) and the report falls inside that window" + (", though an item is due" if s["agenda"] else ""))


def small_ask(c, s, ask):
    now = s["now"]
    r = rr(c, "ask")
    if ask == "time":
        return "what time is it?", f"The user asked the time. It is {clock_of(now)}. Tell them in one short sentence.", [clock_of(now).split(" ")[0]], {}
    if ask == "date":
        return "what day is it today?", f"The user asked the day. It is {weekday(now)} {now.strftime('%Y-%m-%d')}. Tell them in one short sentence.", [weekday(now).lower()], {}
    b = r.randint(12, 96)
    if ask == "battery":
        return "how's my phone battery?", f"The user asked about their phone battery. It is at {b} percent. Tell them in one short sentence.", [str(b)], {"phone": f"screen off, battery {b} %"}
    ch = r.random() < 0.5
    return "is my phone charging?", f"The user asked if their phone is charging. It is {'charging' if ch else 'not charging'}, at {b} percent. Tell them yes or no in one short sentence.", ["charging", "plugged"] if ch else ["not", "isn't", "no "], {"phone": f"screen off, {'charging, ' if ch else ''}battery {b} %"}


def build_plan(u, c, affected=True, speak=True):
    """A weather or calendar reading against a plan. affected: the plan is outdoors / clashes / moved (spoken); otherwise the same reading touches no plan (quiet)."""
    r = rr(c, "plan")
    s = S.new(u, c)
    s["acts"], s["over"] = [], []
    now = s["now"]
    kind = r.choice(["weather_calendar", "weather_calendar", "weather_memory", "clash", "moved"])
    if kind == "moved" and not affected:
        kind = "weather_calendar"
    p, city = c["person"], r.choice(PLACES)
    weather = r.choice(BAD_WEATHER)
    cold = weather == "icy roads"
    temp = "%d °%s" % ((r.randint(-5, 1) if cold else r.randint(4, 24)) if s["unit"] == "C" else (r.randint(21, 33) if cold else r.randint(40, 75)), s["unit"])
    n = r.randint(35, 150)
    t = now + dt.timedelta(minutes=n)
    if kind == "weather_calendar":
        title = (r.choice(OUTDOOR) if affected else r.choice(INDOOR)).format(p=p, city=city)
        S.make_senses(u, c, s, calendar=f"next: {clock_of(t)} {title}, in {n} min", weather=f"{temp}, {weather}")
        why = f"{title} at {clock_of(t)} and the weather reading is {weather}" if affected else f"the reading is {weather} but {title} is indoors: no plan is touched"
        focus = f"The calendar shows {title} at {clock_of(t)}, in {n} minutes. The weather reading is {temp}, {weather}. Tell the user the plan and the reading in one or two short sentences."
        must = S.keywords(title)[:3]
        groups = [S.keywords(title)[:3], weather.split()]
    elif kind == "weather_memory":
        plan = (r.choice(OUTDOOR_PLANS) if affected else r.choice(INDOOR_PLANS)).format(city=city)
        d = (now - dt.timedelta(days=r.randint(1, 5))).date().isoformat()
        s["mem"]["entries"].append((d, d, f"The user{', ' + s['name'] + ',' if s['name'] else ''} plans to {plan} today."))
        s["mem"]["entries"].sort()
        S.make_senses(u, c, s, weather=f"{temp}, {weather}", calendar=None)
        why = f"memory holds the plan to {plan} today and the weather reading is {weather}" if affected else f"the reading is {weather} but the plan ({plan}) is indoors: no plan is touched"
        focus = f"The memory block says the user plans to {plan} today. The weather reading is {temp}, {weather}. Tell the user the plan and the reading in one or two short sentences."
        must = S.keywords(plan)[:2]
        groups = [S.keywords(plan)[:3], weather.split()]
    elif kind == "clash":
        a, b = r.sample(CAL_TITLES, 2)
        t2 = t + dt.timedelta(minutes=0 if affected else 120)
        S.make_senses(u, c, s, calendar=f"next: {clock_of(t)} {a}, in {n} min; {clock_of(t2)} {b}", weather=None)
        why = f"calendar clash: {a} and {b} both at {clock_of(t)}" if affected else f"calendar shows {a} then {b} two hours apart: no clash, no plan touched"
        focus = f"The calendar shows {a} and {b} both at {clock_of(t)}. Tell the user about the clash in one or two short sentences." if affected else ""
        must = S.keywords(a)[:2] + S.keywords(b)[:2]
        groups = [S.keywords(a)[:2], S.keywords(b)[:2]]
    else:
        title = r.choice(INDOOR)
        t_old = t - dt.timedelta(minutes=30)
        S.make_senses(u, c, s, calendar=f"next: {clock_of(t)} {title} (moved from {clock_of(t_old)}), in {n} min", weather=None)
        s["agenda"].append((f"remind {s['ul']} to leave for {title.lower()}", when_clock(t_old - dt.timedelta(minutes=20))))
        why = f"{title} moved from {clock_of(t_old)} to {clock_of(t)}; the agenda plan was for the old time"
        focus = f"The calendar says {title} moved from {clock_of(t_old)} to {clock_of(t)}. Tell the user the plan and the new time in one or two short sentences."
        must = S.keywords(title)[:2]
        groups = [S.keywords(title)[:2], [clock_of(t).split(" ")[0]]]
    S.glance(s, 1, c["mundane"])
    s["groups"] = groups
    if affected:
        return S.set_(s, "speak", "plan_changed", "a reading changes a plan: " + why, focus, moods=["attentive", "curious", "warm"], must=must)
    return S.set_(s, "quiet", "plan_unaffected", why)


PLAN_STYLE = "Say the plan and the reading, or the clash, or the new time, in one or two short sentences, using the words of the calendar and weather lines exactly as written (for example 'heavy rain' or 'strong wind'; say a temperature as 'N degrees'), with no other description of the weather and no guess about what the user will do. Add no advice."


def refl_records(users, total, seed, prefix):
    """Reflections where an intention is already done (answered, reminded and acknowledged, the event passed), with a few where it is still open."""
    rng = random.Random(seed)
    out = []
    for i in range(total):
        u = rng.choice(users)
        r = random.Random("%s-%d" % (prefix, i))
        p, b = u["profile"], u["bank"]
        ul = u["name"] or "the user"
        base = dt.datetime(2027, 1, 4) + dt.timedelta(days=r.randrange(0, 350))
        now = S.day_clock(base, 0) + dt.timedelta(minutes=r.randrange(18 * 12, 23 * 12) * 5)
        kind = r.choice(["answered", "answered", "reminded", "reminded", "passed", "open", "mixed"])
        ev, agenda, completes = [], [], []
        start = now - dt.timedelta(hours=r.randint(8, 14))
        for pr in r.sample(b["history"], r.randint(1, 3)):
            t = start + dt.timedelta(minutes=r.randint(5, 400))
            ev.append({"t": t, "type": "user", "text": pr["user"]})
            ev.append({"t": t, "type": "assistant", "text": RP.untag(pr["assistant"])})
        def done_item():
            k = r.choice(["answered", "reminded", "passed"]) if kind in ("mixed", "open") else kind
            t = now - dt.timedelta(hours=r.randint(1, 5))
            if k == "answered":
                evn = r.choice(EVENTS)
                item = {"what": f"ask {ul} how {evn} went", "when": f"{ul} is back home and not talking to someone", "why": "to follow up on something they said"}
                ev.append({"t": t, "type": "act", "kind": "said", "text": f"How did {evn} go?", "outcome": "answered"})
                ev.append({"t": t + dt.timedelta(minutes=1), "type": "user", "text": r.choice(["It went fine, thanks for asking.", "It went well, I'm glad that's done.", "It was long, but it's over now."])})
                ev.append({"t": t + dt.timedelta(minutes=2), "type": "assistant", "text": r.choice(["Glad to hear it.", "Good, I'm glad it's behind you.", "Thanks for telling me."])})
                return item, {"kw": S.keywords(evn)}
            if k == "reminded":
                task = S.lf(r.choice(p["tasks"]))
                due = t - dt.timedelta(minutes=5)
                item = {"what": f"remind {ul} to {task}", "when": when_clock(due), "why": "they asked for it"}
                ev.append({"t": t, "type": "act", "kind": "said", "text": f"It's about time to {task}.", "outcome": "answered"})
                ev.append({"t": t + dt.timedelta(minutes=1), "type": "user", "text": r.choice(["Thanks for the reminder, I'm on it.", "Right, thanks, I'll do it now.", "Oh yes, thank you."])})
                return item, {"kw": S.keywords(task)}
            evn = r.choice(EVENTS)
            item = {"what": f"ask {ul} how {evn} went", "when": f"{ul} is back home and not talking to someone", "why": "to follow up on something they said"}
            ev.append({"t": t, "type": "overheard", "speaker": ul, "text": f"Just got back from {evn}, it was fine."})
            ev.append({"t": t + dt.timedelta(minutes=1), "type": "user", "text": f"I'm back now, {evn} went fine."})
            ev.append({"t": t + dt.timedelta(minutes=1), "type": "assistant", "text": "Welcome back, glad it went fine."})
            return item, {"kw": S.keywords(evn)}

        def open_item():
            if r.random() < 0.5:
                tsk = S.lf(r.choice(p["tasks"]))
                tt = now + dt.timedelta(days=r.randint(1, 4), hours=r.randint(-2, 3))
                return {"what": f"remind {ul} to {tsk}", "when": when_clock(tt), "why": "they asked for it"}
            return {"what": f"ask {ul} about {r.choice(p['hobbies'])['doing']}", "when": f"{ul} is relaxed, alone and not busy", "why": "to learn more about something they enjoy"}
        if kind in ("answered", "reminded", "passed"):
            item, comp = done_item(); agenda.append(item); completes.append(comp)
        elif kind == "open":
            agenda += [open_item() for _ in range(r.randint(1, 2))]
        else:
            item, comp = done_item(); agenda.append(item); completes.append(comp); agenda.append(open_item())
        agenda = [a for j, a in enumerate(agenda) if a["what"] not in [x["what"] for x in agenda[:j]]]
        ev.sort(key=lambda e: e["t"])
        notes = r.sample(p["notes"], r.randint(0, 2))
        ents = []
        for nt in notes:
            d = (now - dt.timedelta(days=r.randint(3, 60))).date().isoformat()
            ents.append((d, d, nt))
        ents.sort()
        facts = r.sample(p["facts"], r.randint(0, 3))
        expect = {"completes": completes} if completes else {}
        if kind == "open":
            expect["keep"] = True
        out.append({"id": "%s-%04d" % (prefix, i + 1), "uid": u["uid"], "name": u["name"], "kind": "done_" + kind, "tz": u["tz"], "now": now, "agenda": agenda, "events": ev,
                    "entries": ents, "facts": facts, "expect": expect, "long": False})
    return out


def run(profiles_path, outdir, spec="train_q=40,train_qc=10,train_qa=10,train_pa=100,train_pu=30,train_r=32,held_q=3,held_qa=1,held_pa=4,held_pu=2,held_r=4"):
    users = json.load(open(profiles_path))
    tr, he = [u for u in users if not u["heldout"]], [u for u in users if u["heldout"]]
    want = {k: int(v) for k, v in (x.split("=") for x in spec.split(","))}
    os.makedirs(outdir, exist_ok=True)
    rng = random.Random(8080)
    sc = []

    def make(pool, prefix, n, fn, label, tod="day"):
        made = tries = 0
        while made < n and tries < n * 40:
            tries += 1
            u = rng.choice(pool)
            c = S.draw(u, "%s-%s-%d" % (prefix, label, tries), tod)
            try:
                group = fn(u, c)
            except (ValueError, KeyError):
                continue
            group = group if isinstance(group, list) else [group]
            if not all(S.ok_scene(g) for g in group):
                continue
            for g in group:
                g["split"] = "train"
                g["heldout"] = prefix == "h"
            sc.extend(group)
            made += 1
    for pre, pool, q, qc, qa, pa, pu in (("a", tr, want["train_q"], want["train_qc"], want["train_qa"], want["train_pa"], want["train_pu"]),
                                        ("h", he, want["held_q"], 0, want["held_qa"], want["held_pa"], want["held_pu"])):
        make(pool, pre, q, lambda u, c: build_quiet(u, c), "q")
        if qc:
            make(pool, pre, qc, lambda u, c: build_quiet(u, c, ended=True), "qc")
        make(pool, pre, qa, lambda u, c: build_quiet(u, c, addressed=True), "qa")
        # plan pairs: the same draw twice, the reading against a plan (spoken) and against none (quiet)
        make(pool, pre, pu, lambda u, c: [build_plan(u, c, True), build_plan(u, c, False)], "pp")
        make(pool, pre, max(0, pa - pu), lambda u, c: build_plan(u, c, True), "ps")
    rng.shuffle(sc)
    counters = {"a": 0, "h": 0}
    reports, mems, meta = [], [], []
    for s in sc:
        pre = "h" if s["heldout"] else "a"
        counters[pre] += 1
        s["id"] = "%s-%04d" % ("ah" if pre == "h" else "a", counters[pre])
        s["pair"], s["family"] = None, s["reason"]
        s["after"] = s["label"] == "speak" and rng.random() < 0.2
        rs, mem = S.specs_for(s, s["id"])
        reports += rs
        mems.append(mem)
        meta.append({k: s[k] for k in ("id", "uid", "name", "split", "label", "reason", "why", "focus", "moods", "must_any", "call", "after", "pair", "family", "rules", "hist")}
                    | {"kept": [kr["answer"] for kr in s["reports"]], "now": S.ts(s["now"]), "mem_spec": mem["memory"], "groups": s.get("groups", []),
                       "style": PLAN_STYLE if s["reason"] == "plan_changed" else ("Answer exactly what was asked, using only the facts given above. One short sentence, then stop. Add no advice, no opinion, no extra detail." if s["reason"] == "addressed_during_quiet" else "")})
    refl = refl_records(tr, want["train_r"], 91, "g") + refl_records(he, want["held_r"], 92, "gh")
    for f in refl:
        f["split"] = "train"
    json.dump([{**f, "now": S.ts(f["now"]), "events": [{**e, "t": S.ts(e["t"])} for e in f["events"]]} for f in refl], open(os.path.join(outdir, "reflections.json"), "w"))
    json.dump({"reports": reports, "memories": mems, "reflections": [RP.spec_of(f) for f in refl]}, open(os.path.join(outdir, "specs.json"), "w"))
    json.dump(meta, open(os.path.join(outdir, "scenes.json"), "w"))
    print("addon scenes:", len(sc), dict(collections.Counter((s["label"], s["reason"]) for s in sc)), "reflections:", len(refl), dict(collections.Counter(f["kind"] for f in refl)))


def finish(workdir, outdir):
    """After render, answers, reflect, assemble (one split) and judge: split by id, write the add-on files and the README."""
    import judge
    workdir, outdir = os.path.abspath(workdir), os.path.abspath(outdir)
    if os.path.exists(os.path.join(outdir, "heldout-reports.jsonl")):
        raise SystemExit("outdir holds an earlier release: pick a new directory")
    os.makedirs(outdir, exist_ok=True)
    res = json.load(open(os.path.join(workdir, "out", "judge-verdicts.json")))
    bad = {x["id"]: x for x in res if x["bad"]}
    spoken_ids = {json.loads(l)["id"] for l in open(os.path.join(workdir, "out", "reports.jsonl")) if json.loads(l)["answer"] != "[quiet]"}
    if {x["id"] for x in res} != spoken_ids:
        raise SystemExit("judge-verdicts.json does not cover exactly the spoken rows")
    meta = {json.loads(l)["id"]: json.loads(l) for l in open(os.path.join(workdir, "out", "reports-meta.jsonl"))}
    groups = {m["id"]: m.get("groups", []) for m in json.load(open(os.path.join(workdir, "scenes.json")))}
    incomplete = {}
    for l in open(os.path.join(workdir, "out", "reports.jsonl")):
        r = json.loads(l)
        if r["id"] in bad or r["answer"] == "[quiet]" or meta[r["id"]]["reason"] != "plan_changed":
            continue
        body = r["answer"].lower()
        if not all(any(w.lower() in body for w in g) for g in groups.get(r["id"], [])):
            incomplete[r["id"]] = True   # the line does not name both the plan and the reading
    rows = [json.loads(l) for l in open(os.path.join(workdir, "out", "reports.jsonl")) if json.loads(l)["id"] not in bad and json.loads(l)["id"] not in incomplete]
    rrows = [json.loads(l) for l in open(os.path.join(workdir, "out", "reflections.jsonl"))]
    rmeta = [json.loads(l) for l in open(os.path.join(workdir, "out", "reflections-meta.jsonl"))]

    def write(name, items):
        with open(os.path.join(outdir, name), "w") as f:
            for x in items:
                f.write(json.dumps(x, ensure_ascii=False) + "\n")
    write("reports.jsonl", [r for r in rows if not r["id"].startswith("ah-")]); write("heldout2-reports.jsonl", [r for r in rows if r["id"].startswith("ah-")])
    write("reflections.jsonl", [r for r in rrows if not r["id"].startswith("gh-")]); write("heldout2-reflections.jsonl", [r for r in rrows if r["id"].startswith("gh-")])
    write("reports-meta.jsonl", [meta[r["id"]] | {} for r in rows]); write("reflections-meta.jsonl", rmeta)
    # README
    def kind_counts(items):
        return collections.Counter((("quiet" if r["answer"] == "[quiet]" else "speak"), meta[r["id"]]["reason"]) for r in items)
    lines = ["# perception-examples-v4", "",
             "An add-on to v3: NEW rows only (ids `a-`, `ah-`, `g-`, `gh-`), same layout. Reports, memory blocks and reflection inputs come from the app's own Swift renderer; "
             "labels come from the scene plan; spoken answers were written by the 9B under the v3 validators and judged by the v3 judge (`judge.py`, `validate.py` unchanged). Quiet rows are not judged (their answer is exactly `[quiet]`).", ""]
    for name, its in (("reports.jsonl", [r for r in rows if not r["id"].startswith("ah-")]), ("heldout2-reports.jsonl", [r for r in rows if r["id"].startswith("ah-")])):
        kc = kind_counts(its)
        lines += ["## " + name, "", "%d examples (%d quiet, %d speak)." % (len(its), sum(v for (l, _), v in kc.items() if l == "quiet"), sum(v for (l, _), v in kc.items() if l == "speak")), "",
                  "| label | reason | count |", "|---|---|---|"] + ["| %s | %s | %d |" % (l, rsn, v) for (l, rsn), v in sorted(kc.items())] + [""]
    judged = collections.Counter(x["reason"] for x in res)
    dropped = collections.Counter(x["reason"] for x in bad.values())
    per = collections.Counter(c for x in bad.values() for c in x["bad"])
    lines += ["## Judge on the spoken rows", "", "%d plan_changed rows were also dropped because the line did not name both the plan and the reading. The judge's due-item check (criterion 2) is applied by the 9B to every row but its time and 'soon' pattern rules only cover the v3 reasons. %d spoken rows judged, %d kept, %d dropped (criteria: %s; a row can fail several)." % (
        len(incomplete), len(res), len(res) - len(bad), len(bad), ", ".join("%s %d" % (k[1], per.get(k, 0)) for k in sorted(judge.NAMES)) + ", judge call failed %d" % per.get("error", 0)), "",
        "| spoken reason | judged | dropped | kept |", "|---|---|---|---|"] + ["| %s | %d | %d | %d |" % (k, v, dropped.get(k, 0), v - dropped.get(k, 0)) for k, v in sorted(judged.items())] + [""]
    rk = collections.Counter(m["kind"] for m in rmeta)
    lines += ["## Reflections", "", "`reflections.jsonl`: %d examples; `heldout2-reflections.jsonl`: %d. Each input has an intention that the events show already done (`done_answered`, `done_reminded`, `done_passed`), still open (`done_open`: the agenda stays), or both (`done_mixed`); the output leaves out the done one. Kinds: %s." % (
        len([r for r in rrows if not r["id"].startswith("gh-")]), len([r for r in rrows if r["id"].startswith("gh-")]), dict(rk)), "",
        "Probe topics are excluded by the same filter as v3 (so no snow and no two-hour quiet requests); quiet windows are 30 to 90 minutes or until a clock time.", ""]
    open(os.path.join(outdir, "README.md"), "w").write("\n".join(lines))
    print("add-on:", len(rows), "report rows,", len(rrows), "reflections; spoken judged", len(res), "dropped", len(bad))
