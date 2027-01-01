"""Reflection scenes: the input a planning step reads (the time, the memory block, the agenda, what happened since the last step) and what a
right output must and must not contain. The 9B drafts the output (stage `reflect`); these expectations decide whether the draft is kept."""
import datetime as dt, json, random, re
from pools import *
from texts import SAID_OTHER, EVENTS
from scenes import lf, keywords, day_clock, ts
from validate import PROBE

TAG = re.compile(r"^\[mood:[a-z]+(?::[123])?\]\s*")
KINDS = [("reminder", 100), ("event", 50), ("fact", 40), ("keep", 45), ("complete", 30), ("empty", 30), ("mixed", 45), ("long", 24)]


def untag(s):
    return TAG.sub("", s).strip()


def future(now, r, days=(1, 4), hours=(8, 20)):
    d = now + dt.timedelta(days=r.randint(*days))
    return day_clock(d, 0) + dt.timedelta(minutes=r.randrange(hours[0] * 12, hours[1] * 12) * 5)


def filler(u, r, start, end, n_pairs, n_over, n_acts, pool_pairs, pool_over):
    ev = []
    span = (end - start).total_seconds()
    pairs = r.sample(pool_pairs, min(n_pairs, len(pool_pairs)))
    for p in pairs:
        t = start + dt.timedelta(seconds=r.uniform(0.02, 0.98) * span)
        ev.append({"t": t, "type": "user", "text": p["user"]})
        ev.append({"t": t, "type": "assistant", "text": untag(p["assistant"])})
    for o in r.sample(pool_over, min(n_over, len(pool_over))):
        t = start + dt.timedelta(seconds=r.uniform(0.02, 0.98) * span)
        ev.append({"t": t, "type": "overheard", "speaker": o[0], "text": o[1]})
    for _ in range(n_acts):
        t = start + dt.timedelta(seconds=r.uniform(0.05, 0.97) * span)
        k = r.choice(["said", "said", "face", "looked", "noted"])
        text = {"said": untag(r.choice(SAID_OTHER)), "face": r.choice(["curious", "warm", "attentive", "playful", "thinking"]), "looked": None,
                "noted": r.choice(["The user seems tired today.", "The user hummed a tune while cooking.", "The user is wearing a new jacket."])}[k]
        ev.append({"t": t, "type": "act", "kind": k, "text": text, "outcome": r.choice(["ignored", "ignored", "answered"])})
    return ev


def plan(users, total, seed, prefix):
    rng = random.Random(seed)
    jobs = []
    tw = sum(w for _, w in KINDS)
    for k, w in KINDS:
        jobs += [k] * max(1, round(total * w / tw))
    rng.shuffle(jobs)
    out = []
    for i, kind in enumerate(jobs):
        u = rng.choice([x for x in users if x["day"]] if kind == "long" and any(x["day"] for x in users) else users)
        r = random.Random("%s-%d" % (prefix, i))
        p, b = u["profile"], u["bank"]
        ul = u["name"] or "the user"
        now = day_clock(dt.datetime(2027, 1, 4) + dt.timedelta(days=r.randrange(0, 350)), 0) + dt.timedelta(minutes=r.randrange(8 * 12, 23 * 12) * 5)
        long = kind == "long"
        span_h = r.randint(60, 90) if long else r.randint(6, 30)
        start = now - dt.timedelta(hours=span_h)
        pool_pairs = list(b["history"]) + (list(u["day"]["pairs"]) if u["day"] else [])
        pool_over = [(ul, e["user"]) for e in b["exchange"]] + [("someone else", e["other"]) for e in b["exchange"]] + [(ul, m) for m in b["mutter"]]
        if u["day"]:
            pool_over += [(ul if o["who"] == "user" else "someone else", o["text"]) for o in u["day"]["overheard"]]
        if long:
            n = (len(pool_pairs), min(len(pool_over), 26), 10)
        elif kind == "empty":
            n = (0, 0, 0)
        elif kind == "keep":
            n = (r.randint(0, 2), r.randint(0, 2), r.randint(0, 1))
        else:
            n = (r.randint(1, 5), r.randint(0, 4), r.randint(0, 3))
        ev = filler(u, r, start, now - dt.timedelta(minutes=5), *n, pool_pairs, pool_over)
        if kind == "empty":
            ev = [{"t": start + dt.timedelta(hours=r.randint(1, max(2, span_h - 2))), "type": "act", "kind": r.choice(["face", "looked"]), "text": "curious", "outcome": "ignored"}
                  for _ in range(r.randint(0, 2))]
            for e in ev:
                if e["kind"] == "looked":
                    e["text"] = None
        agenda, expect = [], {}
        # memory
        notes = r.sample(p["notes"], r.randint(2, 5) if long else r.randint(0, 3))
        entries = []
        for j, nt in enumerate(sorted(notes)):
            a = (now - dt.timedelta(days=r.randint(3, 90))).date()
            entries.append((a.isoformat(), a.isoformat(), nt))
        entries.sort()
        if long:   # a long memory block: every note, and more dated lines from the earlier chats
            for pr in r.sample(pool_pairs, min(12, len(pool_pairs))):
                a = (now - dt.timedelta(days=r.randint(5, 120))).date()
                entries.append((a.isoformat(), a.isoformat(), "The user said: " + pr["user"]))
            entries.sort()
        facts = r.sample(p["facts"], r.randint(1, 6) if long else r.randint(0, 3))
        if u["name"] and r.random() < 0.7:
            facts.insert(0, r.choice(["I'm %s", "my name is %s"]) % u["name"])
        task = lf(r.choice(p["tasks"]))
        task2 = lf(r.choice([t for t in p["tasks"] if lf(t) != task]))
        sig = []
        if kind in ("reminder", "mixed", "long"):
            t = future(now, r)
            at = now - dt.timedelta(minutes=r.randint(20, 400))
            phr = r.choice(["tomorrow", "on %s" % weekday(t)]) if (t.date() - at.date()).days == 1 else "on %s" % weekday(t)
            tm = clock_of(t).replace(":00", "") if r.random() < .5 else clock_of(t)
            when_phr = f"{phr} around {tm}" if r.random() < .6 else f"{phr} at {tm}"
            ev.append({"t": at, "type": "user", "text": r.choice([f"Remind me to {task} {when_phr}.", f"Can you remind me to {task} {when_phr}?", f"I need to {task} {when_phr}, nudge me?"])})
            ev.append({"t": at, "type": "assistant", "text": r.choice([f"I will, {when_phr}.", f"Sure, I'll remind you {when_phr}.", "Done, I'll make sure you remember."])})
            expect["reminder"] = {"kw": keywords(task), "date": t.strftime("%Y-%m-%d")}
        if kind in ("event", "mixed", "long"):
            t = future(now, r, (2, 6), (9, 18))
            evn = r.choice(EVENTS)
            at = now - dt.timedelta(minutes=r.randint(30, 500))
            ev.append({"t": at, "type": "user", "text": f"I have {evn} on {weekday(t)} at {clock_of(t)}."})
            ev.append({"t": at, "type": "assistant", "text": r.choice(["Good to know, I hope it goes well.", "Thanks for telling me, that's coming up soon.", "I'll keep that in mind."])})
            expect["event"] = {"kw": keywords(evn), "date": t.strftime("%Y-%m-%d")}
        if kind in ("fact", "mixed", "long"):
            f = r.choice([x for x in p["facts"] if x not in facts] or p["facts"])
            at = now - dt.timedelta(minutes=r.randint(30, 500))
            ev.append({"t": at, "type": "user", "text": r.choice(["By the way, ", "Oh, ", "Just so you know, ", ""]) + f + "."})
            ev.append({"t": at, "type": "assistant", "text": r.choice(["Thanks for telling me.", "Good to know.", "I'll remember that."])})
            expect["fact"] = {"kw": keywords(f)}
            facts = [x for x in facts if x != f]
        if kind in ("keep", "mixed", "complete", "long") or r.random() < 0.3:
            for j in range(r.randint(1, 3) if kind == "keep" else r.randint(0, 2)):
                if r.random() < 0.5:
                    t = future(now, r, (1, 5))
                    agenda.append({"what": f"remind {ul} to {lf(r.choice(p['tasks']))}", "when": when_clock(t), "why": "they asked for it"})
                else:
                    agenda.append({"what": f"ask {ul} how {r.choice(EVENTS)} went", "when": f"{ul} is back home and not talking to someone", "why": "to follow up on something they said"})
            agenda = [a for i2, a in enumerate(agenda) if a["what"] not in [x["what"] for x in agenda[:i2]]]
        if kind == "complete":
            t = day_clock(now, 0) + dt.timedelta(hours=r.randint(9, 18))
            agenda.insert(0, {"what": f"remind {ul} to {task}", "when": when_clock(t), "why": "they asked for it"})
            at = t + dt.timedelta(minutes=2)
            ev.append({"t": at, "type": "act", "kind": "said", "text": f"It's about time to {task}.", "outcome": "answered"})
            ev.append({"t": at + dt.timedelta(minutes=1), "type": "user", "text": r.choice(["Thanks for the reminder, I'm on it.", "Right, thanks, I'll do it now.", "Oh yes, thank you."])})
            expect["complete"] = {"kw": keywords(task)}
        if kind == "keep":
            expect["keep"] = True
        if kind == "empty":
            agenda = []
            expect["empty"] = True
        ev.sort(key=lambda e: e["t"])
        out.append({"id": "%s-%04d" % (prefix, i + 1), "uid": u["uid"], "name": u["name"], "kind": kind, "tz": u["tz"], "now": now, "agenda": agenda, "events": ev,
                    "entries": entries, "facts": facts, "expect": expect, "long": long})
    return out


def spec_of(f):
    return {"id": f["id"], "tz": f["tz"], "now": ts(f["now"]),
            "memory": {"entries": [{"from": a, "to": b, "text": t} for a, b, t in f["entries"]], "facts": f["facts"]},
            "agenda": [{"what": a["what"], "when": a["when"]} for a in f["agenda"]],
            "events": [{"t": ts(e["t"]), "type": e["type"], "text": e.get("text"), "speaker": e.get("speaker"), "kind": e.get("kind"), "outcome": e.get("outcome")} for e in f["events"]]}
