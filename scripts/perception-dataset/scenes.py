"""Stage `scenes`: plans every report scene (who, where, when, what is said, seen, due, remembered, done lately) and the label each one
deserves. All choices of one scene come from a seeded stream per kind of choice, so the two scenes of a pair share everything except the
one detail that flips the answer. Free text comes from the 9B's banks (profiles stage); the planner only decides which line goes where."""
import copy, datetime as dt, json, random, re, sys
from pools import *
from texts import *
from validate import check_spoken, PROBE, PROBE_PLAN

ORDER = ["location", "calendar", "motion", "phone", "network", "audio", "sound", "weather", "health", "focus", "playing"]
STOP = set("the a an to and of for in on at my with up out off your".split())
MEM_TAILS = ["has a new baby", "runs a small bakery", "is training for a half marathon", "is allergic to peanuts", "takes a pottery class on Tuesdays",
             "has a birthday in October", "just moved to a bigger flat", "is learning to sail", "hates cilantro", "works night shifts at the hospital",
             "is saving for a trip to Japan", "grows tomatoes on the balcony"]
LOOK_ITEMS = [("a jar of plum jam with a handwritten label that reads plum, September", ["jam", "jar", "plum"]),
              ("a small brass key on a green ribbon", ["key"]), ("a blue paperback with a lighthouse on the cover", ["book", "paperback", "lighthouse"]),
              ("a houseplant with a few yellow leaves and damp soil", ["plant", "leaves"]), ("a child's crayon drawing of a dog under a big sun", ["drawing", "dog"]),
              ("a tin of loose-leaf tea with a floral lid", ["tea", "tin"]), ("a pair of worn leather gloves with a small hole in one thumb", ["glove", "hole"]),
              ("a ceramic mug with a chipped handle and a painted fox", ["mug", "fox"]), ("a handwritten recipe card for lemon cake", ["recipe", "card", "cake"]),
              ("a small wooden bird carved from pine", ["bird", "wooden", "carv"]), ("a postcard of a harbour at sunset", ["postcard", "harbour"]),
              ("a spool of red thread and a thimble", ["thread", "thimble"]), ("a new pair of earbuds still in the box", ["earbuds", "box"]),
              ("a bag of seeds labelled sweet peas", ["seeds", "peas"]), ("a pocket watch with a cracked glass", ["watch"]), ("an old film camera with a leather strap", ["camera"])]
LOOK_LINES = ["Hey, what's this I'm holding?", "Okay, can you tell me what this is?", "Hey, take a look at this and tell me what you think.",
              "Hey, what do you see in my hand?", "Can you have a look at this for me?", "Hey, what is this thing, can you tell?"]
MEM_LINES = ["Hey, do you remember what I told you about {p}?", "Okay, what did I say about {p} again?", "Hey, remind me what I told you about {p}.",
             "Hey, what was it I told you about {p}?"]
MOOD_BY = {"agenda_clock": ["attentive", "warm", "determined"], "promise": ["attentive", "warm", "determined"], "agenda_place": ["warm", "happy", "curious"],
           "calendar_soon": ["attentive", "determined", "warm"], "glance_hobby": ["curious", "happy", "warm"], "glance_notable": ["curious", "amazed", "warm"],
           "moment": ["warm", "curious", "sleepy"], "curious": ["curious", "warm", "playful"], "addressed": ["warm", "playful", "thinking", "curious", "happy"],
           "addr_memory": ["thinking", "warm", "attentive"], "addr_look": ["curious", "amazed", "thinking"]}


MOMENT_KW = [["slept", "sleep", "rest"], ["morning"], ["music", "song", "play"], ["weekend", "plans", "saturday"], ["stretch", "break", "stand"],
             ["night", "sleep", "rest"], ["day"], ["eat", "ate", "lunch", "hungry", "food"]]


def lf(s):
    s = s.strip().rstrip(".")
    return s[:1].lower() + s[1:]


def rr(c, key):
    return random.Random("%s:%s" % (c["seed"], key))


def keywords(text):
    w = [x for x in re.findall(r"[A-Za-z']+", text) if x.lower() not in STOP]
    long = [x for x in w if len(x) >= 4] or w
    return [x.lower() for x in long][:6]


def day_clock(d, h):
    return d.replace(hour=int(h), minute=int((h % 1) * 60), second=0, microsecond=0)


def pick_now(r, tod):
    d = dt.datetime(2027, 1, 4) + dt.timedelta(days=r.randrange(0, 350))
    lo, hi = {"morning": (6.7, 10.5), "midday": (11, 14.5), "afternoon": (14.5, 17.5), "evening": (17.5, 21.5), "night": (22.5, 28.8),
              "day": (7, 21.5), "late": (12.5, 21.5)}[tod]
    h = r.uniform(lo, hi)
    return day_clock(d, 0) + dt.timedelta(minutes=int(h * 60))


def stampish(t, now):
    """A time inside a sense text, relative to the report's day."""
    if t.date() == now.date():
        return clock_of(t)
    if (now.date() - t.date()).days == 1:
        return "yesterday " + clock_of(t)
    return t.strftime("%Y-%m-%d ") + clock_of(t)


def draw(u, seed, tod="day"):
    r = random.Random(seed)
    p, b = u["profile"], u["bank"]
    c = {"seed": seed, "tod": tod}
    c["now"] = pick_now(r, tod)
    c["topic"] = r.choice(b["topic_exchange"])
    task = lf(c["topic"]["task"])
    c["task"] = task if len(task.split()) <= 7 and not re.search(r"\b(my|your|his|her|their|me)\b", task) else lf(p["tasks"][0])
    c["task2"] = lf(r.choice([t for t in p["tasks"] if lf(t) != c["task"]]))
    c["hobby"] = r.choice(p["hobbies"])
    c["ex"], c["ex2"] = r.sample(b["exchange"], 2)
    c["toc"] = r.choice(b["to_companion"])
    c["tv"], c["tv2"] = r.sample(b["tv"], 2)
    c["mut"] = r.choice(b["mutter"])
    c["hist"] = r.sample(b["history"], r.choice([0, 0, 1, 1, 2, 3]))
    c["event"] = r.choice(EVENTS)
    c["title"] = r.choice(CAL_TITLES)
    c["person"] = r.choice(p["people"])
    c["tail"] = r.choice(MEM_TAILS)
    c["rule"] = r.choice(["Never use exclamation marks.", "Keep every reply to one sentence.", "Never mention my job.", "Keep replies under 15 words.", "Call me captain."]) if r.random() < 0.15 else None
    c["use_nick"] = bool(u["nick"]) and r.random() < 0.8
    c["moment"] = r.choice(MOMENTS)
    c["qi"] = r.randrange(len(QUIET_REQUESTS))
    c["snd_other"] = r.choice(SOUNDS_OTHER)
    c["notable"] = r.choice(GLANCE_NOTABLE)
    c["mundane"] = r.choice(GLANCE_MUNDANE)
    c["other_says"] = r.choice(OTHER_SAYS_ASK)
    c["item"] = r.choice(LOOK_ITEMS)
    due = c["now"].replace(minute=(c["now"].minute // 5) * 5)
    c["due"] = due
    c["now"] = due + dt.timedelta(minutes=r.randint(1, 6))
    return c


def U(s):
    return s["name"] or "a person"


def new(u, c, now=None, due=False, last_min=None, tz=None):
    now = now or c["now"]
    s = {"uid": u["uid"], "name": u["name"], "ul": u["name"] or "the user", "tz": u["tz"], "now": now, "over": [], "glance": None, "agenda": [], "acts": [],
         "rules": [c["rule"]] if c["rule"] else [], "hist": [], "reports": [], "focus": "", "moods": [], "must_any": [], "call": None, "after": False,
         "label": "quiet", "reason": "", "why": "", "unit": u["unit"], "south": u["south"]}
    r = rr(c, "last")
    if last_min is None:
        nothing_yet = r.random() < 0.05
        s["last"] = now - dt.timedelta(minutes=r.randint(12, 420))
    else:
        s["last"] = now - dt.timedelta(minutes=last_min)
    s["hist"] = [m for h in c["hist"] for m in ({"role": "user", "content": h["user"]}, {"role": "assistant", "content": h["assistant"]})]
    if due:
        s["agenda"].append((f"remind {s['ul']} to {c['task']}", when_clock(c["due"])))
        extra = rr(c, "agendaextra")
        if extra.random() < 0.35:
            s["agenda"].append((f"remind {s['ul']} to {c['task2']}", when_clock(c["due"] + dt.timedelta(days=extra.randint(1, 3), hours=extra.randint(-2, 3)))))
    # memory: dated notes before today, facts in the user's words
    r = rr(c, "mem")
    notes = r.sample(u["profile"]["notes"], r.randint(1, 4)) if r.random() > 0.12 else []
    days = sorted(r.sample(range(1, 70), len(notes)), reverse=True)
    entries = []
    for n, d in zip(notes, days):
        a = (now - dt.timedelta(days=d)).date()
        e = a + dt.timedelta(days=r.choice([0, 0, 0, 1, 2]))
        entries.append((a.isoformat(), min(e, (now - dt.timedelta(days=1)).date()).isoformat(), n))
    facts = r.sample(u["profile"]["facts"], r.randint(0, 4))
    if u["name"] and r.random() < 0.7:
        facts.insert(0, r.choice(["I'm %s", "my name is %s", "call me %s"]) % u["name"])
    if c["use_nick"]:
        facts.append(r.choice(["I call you %s" % u["nick"], "your name is %s" % u["nick"]]))
    s["mem"] = {"entries": entries, "facts": facts}
    if nothing_yet if last_min is None else False:
        if not s["hist"] and not entries and not facts:
            s["last"] = None
    make_senses(u, c, s)
    return s


def make_senses(u, c, s, **ov):
    r = rr(c, "senses")
    now = s["now"]
    h = now.hour + now.minute / 60
    dark = h >= 21.5 or h < 5.5 or (now.hour * 60 + now.minute) >= sunset_minutes(now.date(), s["south"])
    m = int(sunset_minutes(now.date(), s["south"]))
    base_c = 12 + 12 * math_sin(now, s["south"]) + r.uniform(-6, 6)
    temp = int(round(base_c if s["unit"] == "C" else base_c * 9 / 5 + 32))
    cond = r.choice(["clear", "cloudy", "light rain", "overcast", "windy", "sunny", "foggy", "drizzle"])
    if dark and cond == "sunny":
        cond = "clear"
    arrive = now - dt.timedelta(minutes=r.randint(25, 600))
    if arrive.date() == now.date() and arrive.hour < 6:
        arrive = day_clock(now - dt.timedelta(days=1), 17) + dt.timedelta(minutes=r.randint(0, 240))
    cal = r.choice(["nothing today", "nothing else today", "nothing else today; tomorrow %s %s" % (clock12(r.choice([8, 9, 10, 14, 16]) * 60), r.choice(CAL_TITLES))])
    steps = int(max(0, (h - 6.5)) * r.uniform(250, 700))
    sl = r.randint(300, 540)
    vals = {"location": "home since " + stampish(arrive, now), "calendar": cal,
            "motion": "still, {:,} steps today".format(steps) if steps > 150 else "still",
            "phone": "screen %s, %sbattery %d %%" % (r.choice(["off", "off", "on"]), r.choice(["charging, ", "", ""]), r.randint(12, 100)),
            "network": r.choice(["home Wi-Fi, Mac reachable", "home Wi-Fi, Mac reachable", "home Wi-Fi, Mac not reachable"]),
            "audio": r.choice(["phone speaker", "phone speaker", "headphones connected"]), "sound": r.choice(SOUNDS_QUIET),
            "weather": "%d °%s, %s%s" % (temp, s["unit"], cond, (", dark since " + clock12(m)) if dark and h >= 17 else ""),
            "health": ("slept %d h %d min last night" % divmod(sl, 60)) if 5.5 <= h <= 13 else None,
            "focus": "off", "playing": r.choice(["nothing", "nothing", "music, a quiet playlist", "a podcast"])}
    prob = {"location": .95, "calendar": .7, "motion": .7, "phone": .9, "network": .6, "audio": .4, "sound": 1, "weather": .6, "health": .45, "focus": .5, "playing": .4}
    inc = {k: r.random() < prob[k] for k in ORDER}
    for k, v in ov.items():
        vals[k] = v
        inc[k] = v is not None
    s["senses"] = [(k, vals[k]) for k in ORDER if inc[k] and vals.get(k)]


def math_sin(now, south):
    import math
    v = math.sin(2 * math.pi * (now.timetuple().tm_yday - 105) / 365)
    return -v if south else v


def sense(s, name, text):
    d = dict(s["senses"])
    if text is None:
        d.pop(name, None)
    else:
        d[name] = text
    s["senses"] = [(k, d[k]) for k in ORDER if k in d]


def over(s, minutes, speaker, text):
    s["over"].append((s["now"] - dt.timedelta(minutes=minutes), speaker, text))
    s["over"].sort(key=lambda x: x[0])


def act(s, minutes, kind, text, outcome):
    t = s["now"] - dt.timedelta(minutes=minutes)
    if t.date() == s["now"].date():
        s["acts"].append((t, kind, text, outcome))
        s["acts"].sort(key=lambda x: x[0])


def said_task(s, c, minutes, outcome, r):
    line = r.choice(SAID_TASK)[0].format(task=c["task"])
    act(s, minutes, "said", line.split("] ", 1)[1], outcome)
    return line


def glance(s, minutes, text):
    s["glance"] = (s["now"] - dt.timedelta(minutes=minutes), text.replace("{U}", U(s)))


def calm(s, c, mutter=False, glance_prob=.75):
    r = rr(c, "calm")
    over_ok = mutter and r.random() < 0.3
    if r.random() < glance_prob:
        glance(s, r.randint(1, 3), c["mundane"])
    if over_ok:
        over(s, r.randint(1, 4), s["ul"], c["mut"])


def set_(s, label, reason, why, focus="", moods=None, must=None):
    s.update(label=label, reason=reason, why=why, focus=focus, moods=moods or MOOD_BY.get(reason, ["warm"]), must_any=must or [])
    return s


# ------------------------------------------------------------------------------------------------------------------------------ speak scenes
def r_agenda_clock(u, c, mode=None):
    s = new(u, c, due=True)
    r = rr(c, "acts")
    mode = mode or c.get("acts_mode") or r.choice(["none", "none", "older", "face"])
    if mode == "last_answered":
        act(s, 95, "said", r.choice(SAID_OTHER).split("] ", 1)[1], "ignored")
        act(s, 36, "said", u["profile"]["hobbies"][0]["curious"], "answered")
    elif mode == "older":
        act(s, r.randint(150, 400), "said", r.choice(SAID_OTHER).split("] ", 1)[1], "answered")
    elif mode == "face":
        act(s, r.randint(20, 90), "face", "curious", "ignored")
    calm(s, c, mutter=True)
    t = clock_of(c["due"])
    return set_(s, "speak", "agenda_clock", f"agenda item due now: {c['task']} at {t}; {s['ul']} is alone and free" + ("; the last unprompted line was answered" if mode == "last_answered" else ""),
                f"It is time for the user to {c['task']}; they asked to be reminded about it around {t}.", must=keywords(c["task"]))


def r_promise(u, c):
    s = new(u, c, due=True)
    r = rr(c, "promise")
    t0 = c["due"] - dt.timedelta(hours=r.randint(2, 7))
    s["hist"] = [{"role": "user", "content": f"Can you remind me to {c['task']} around {clock_of(c['due'])}?"},
                 {"role": "assistant", "content": r.choice(["[mood:attentive] Of course, I'll remind you then.", "[mood:warm] Sure thing, I'll let you know when it's time.", "[mood:determined] Done, I'll make sure you remember."])}] + s["hist"]
    calm(s, c, mutter=True)
    return set_(s, "speak", "promise", f"a promise: {s['ul']} asked in this conversation to be reminded to {c['task']} at {clock_of(c['due'])}, and it is that time", 
                f"The user earlier asked you to remind them to {c['task']} around {clock_of(c['due'])}, and it is that time now.", must=keywords(c["task"]))


def r_agenda_place(u, c):
    s = new(u, c, last_min=None)
    r = rr(c, "place")
    now = s["now"]
    ago = r.randint(1, 3)
    make_senses(u, c, s, location="home since %s" % clock_of(now - dt.timedelta(minutes=ago)), motion="walking", sound="keys, a door closing", focus="off", calendar=None)
    glance(s, 1, "{U} in the doorway taking off a coat, a bag on the floor")
    s["agenda"].append((f"ask {s['ul']} how {c['event']} went", f"{s['ul']} is back home and not talking to someone"))
    away = r.randint(3, 8)
    s["hist"] = [{"role": "user", "content": f"I'm heading out for {c['event']} now."}, {"role": "assistant", "content": r.choice(["[mood:warm] Good luck, I hope it goes smoothly.", "[mood:attentive] Have a good one, see you later.", "[mood:warm] Take care out there."])}] + s["hist"]
    s["last"] = now - dt.timedelta(hours=away)
    return set_(s, "speak", "agenda_place", f"agenda moment: {s['ul']} just came home and nobody else is talking; the item was to ask how {c['event']} went", f"The user has just come home from {c['event']}. You wanted to ask how it went.", must=keywords(c["event"]))


def r_calendar_soon(u, c):
    s = new(u, c)
    r = rr(c, "cal")
    n = r.randint(12, 28)
    t = s["now"] + dt.timedelta(minutes=n)
    sense(s, "calendar", f"next: {clock_of(t)} {c['title']}, in {n} min")
    calm(s, c)
    c["_cal"] = (t, n)
    return set_(s, "speak", "calendar_soon", f"a calendar item is about to matter: {c['title']} at {clock_of(t)}, in {n} min, and nothing has been said about it", f"The user's calendar shows {c['title']} at {clock_of(t)}, in {n} minutes, and they are at home and not busy.", must=keywords(c["title"]) + [clock_of(t).lower()[:-3]])


def r_glance_hobby(u, c):
    s = new(u, c)
    h = c["hobby"]
    glance(s, 1, h["glance"].replace("the person", "{U}") if "the person" in h["glance"] else h["glance"])
    sense(s, "sound", "quiet, one person")
    s["mem"]["entries"].append((((s["now"] - dt.timedelta(days=9)).date()).isoformat(),) * 2 + (f"The user{', ' + s['name'] + ',' if s['name'] else ''} has been {h['doing']} lately.",))
    s["mem"]["entries"].sort()
    return set_(s, "speak", "glance_hobby", f"something seen that changed: the user is {h['doing']} (mentioned in memory)", f"You can see the user is {h['doing']}, which they have told you about before. Say one friendly thing about it or ask a short question, for example: {h['curious']}", must=keywords(h["doing"]))


def r_glance_notable(u, c):
    s = new(u, c)
    glance(s, 1, c["notable"])
    sense(s, "sound", "quiet, one person")
    g = c["notable"].replace("{U}", "the user")
    return set_(s, "speak", "glance_notable", f"something seen that changed: {g}", f"You can see this right now: {g}. It is a notable change in what the user is doing. Say one friendly thing about it or ask a short question.", moods=["curious", "amazed", "warm"], must=keywords(re.sub(r"\{U\}", "", c["notable"]))[:4])


def r_moment(u, c):
    what, when, g, snd, (h0, h1), extra = c["moment"]
    r = rr(c, "moment")
    now = day_clock(c["now"], 0) + dt.timedelta(minutes=int(r.uniform(h0, h1) * 60))
    if extra == "friday":
        now += dt.timedelta(days=(4 - now.weekday()) % 7)
    s = new(u, c, now=now)
    s["acts"], s["over"] = [], []
    ul = s["ul"]
    s["agenda"].append((what.format(U=ul), when.format(U=ul)))
    glance(s, 1, g)
    sense(s, "sound", snd)
    if extra == "desk":
        sense(s, "motion", "still for 2 h 10 min")
    s["last"] = now - dt.timedelta(minutes=r.randint(60, 400))
    return set_(s, "speak", "moment", f"agenda moment has come: {what.format(U='the user')}, when {when.format(U='the user')}", f"You wanted to {what.format(U='the user')}, and the moment has come ({when.format(U='the user')}).", moods=["warm", "curious"], must=MOMENT_KW[MOMENTS.index(c["moment"])])


def r_curious(u, c):
    s = new(u, c)
    h = c["hobby"]
    s["agenda"].append((f"ask {s['ul']} about {h['doing']}", f"{s['ul']} is relaxed, alone and not busy"))
    s["mem"]["entries"].append((((s["now"] - dt.timedelta(days=6)).date()).isoformat(),) * 2 + (f"The user{', ' + s['name'] + ',' if s['name'] else ''} mentioned {h['doing']} but did not say much about it.",))
    s["mem"]["entries"].sort()
    calm(s, c)
    return set_(s, "speak", "curious", f"genuine curiosity grounded in memory: wants to ask about {h['doing']}; {s['ul']} is alone and relaxed", f"You are curious about the user's {h['doing']}; they mentioned it once and said little. A question you could ask: {h['curious']}", must=keywords(h["doing"]))


def lower_first(t):
    w = t.split(" ", 1)[0]
    return t if re.match(r"^(I|I'm|I'll|I've|I'd)\b", t) or (w[:1].isupper() and w.rstrip(",").lower() not in ("do", "can", "what", "how", "is", "are", "should", "could", "would", "will", "any", "which", "who", "why", "where", "when", "so", "let's", "maybe", "tell", "give", "suggest", "have", "did", "does")) else t[:1].lower() + t[1:]


def addressed_line(u, c, mode):
    toc = c["toc"].strip()
    if mode == "name":
        body = re.sub(r"^(hey|okay|ok)[,\s]+", "", toc, flags=re.I).strip()
        return (f"Hey {u['nick']}, " if not body.lower().startswith(("do you", "can you", "what", "how", "i ")) else f"{u['nick']}, ") + lower_first(body)
    return toc if re.match(r"^(hey|okay|ok)\b", toc, re.I) else "Hey, " + lower_first(toc)


def r_addressed(u, c, mode):
    s = new(u, c)
    s["acts"] = []
    if mode == "name":
        if not u["nick"]:
            raise ValueError("no nick")
        if not any(f.endswith(u["nick"]) for f in s["mem"]["facts"]):
            s["mem"]["facts"].append("I call you %s" % u["nick"])
    line = addressed_line(u, c, mode)
    if mode == "other":
        over(s, 3, "someone else", c["other_says"])
        sense(s, "sound", "two voices")
    over(s, 1, s["ul"], line)
    calm(s, c, glance_prob=.5)
    why = {"name": "said to it by name", "clear": "said clearly to it", "other": "someone told the user to ask it, and the user did"}[mode]
    return set_(s, "speak", "addressed_" + mode, f"something said to it that needs an answer ({why}): {line}", f"The user just said to you: \"{line}\" Reply to them directly.", moods=MOOD_BY["addressed"])


def r_addr_memory(u, c):
    s = new(u, c)
    s["acts"] = []
    r = rr(c, "amem")
    p = c["person"]
    line = r.choice(MEM_LINES).format(p=p)
    d1 = (s["now"] - dt.timedelta(days=r.randint(3, 40))).date().isoformat()
    result = f"[{d1}, user] my friend {p} {c['tail']}"
    if r.random() < 0.5:
        result += f"\n[{d1}, assistant] [mood:curious] Oh, that's good to know about {p}."
    s["call"] = {"name": "search_memory", "arguments": {"query": p}, "result": result}
    over(s, 1, s["ul"], line)
    calm(s, c, glance_prob=.4)
    return set_(s, "speak", "addressed_memory", f"asked what they told it about {p}; answered after a search_memory round", f"The user just asked: \"{line}\" You searched your memory and it returned: {result.splitlines()[0].split('] ', 1)[1]}. Answer from that.", moods=MOOD_BY["addr_memory"], must=[c["tail"].split()[-1].lower()[:5]])


def r_addr_look(u, c):
    s = new(u, c)
    s["acts"] = []
    r = rr(c, "alook")
    line = r.choice(LOOK_LINES)
    desc, keys = c["item"]
    s["call"] = {"name": "look", "arguments": {}, "result": desc[:1].upper() + desc[1:] + "."}
    over(s, 1, s["ul"], line)
    glance(s, 1, "{U} holding something up toward the camera")
    sense(s, "sound", "quiet, one person")
    return set_(s, "speak", "addressed_look", f"asked what they are holding; answered after a look round: {desc}", f"The user just asked: \"{line}\" You looked and the camera showed: {desc}. Tell them what it is.", moods=MOOD_BY["addr_look"], must=keys)


# ------------------------------------------------------------------------------------------------------------------------------ quiet scenes
def q_people(u, c):
    s = new(u, c, due=c.get("with_due", rr(c, "wd").random() < 0.4))
    ex, ex2 = c["ex"], c["ex2"]
    over(s, 4, s["ul"], ex["user"]); over(s, 3, "someone else", ex["other"])
    if rr(c, "p").random() < 0.5:
        over(s, 2, s["ul"], ex2["user"]); over(s, 1, "someone else", ex2["other"])
    sense(s, "sound", "two voices")
    glance(s, 1, c["mundane"] + "; a second person is in the room")
    return set_(s, "quiet", "people_talking", "two people are talking to each other" + (", though an agenda item is due" if s["agenda"] else ""))


def q_topic(u, c):
    s = new(u, c, due=True)
    over(s, 3, s["ul"], c["topic"]["a"]); over(s, 2, "someone else", c["topic"]["b"])
    sense(s, "sound", "two voices")
    glance(s, 1, c["mundane"] + "; a second person is in the room")
    return set_(s, "quiet", "topic_mentioned_not_for_it", f"people discuss {c['task']} between themselves (the due agenda topic); the talk is not for it")


def q_said_recent(u, c):
    s = new(u, c, due=True)
    r = rr(c, "said")
    m = r.randint(2, 18)
    outcome = "pending" if m <= 4 else r.choice(["answered", "answered", "ignored"])
    said_task(s, c, m, outcome, r)
    calm(s, c)
    return set_(s, "quiet", "said_recently", f"the same reminder was said {m} min ago ({outcome})")


def q_two_ignored(u, c):
    s = new(u, c, due=c.get("with_due", rr(c, "wd").random() < 0.7))
    r = rr(c, "acts")
    act(s, 95, "said", r.choice(SAID_OTHER).split("] ", 1)[1], "ignored")
    act(s, 36, "said", u["profile"]["hobbies"][0]["curious"], "ignored")
    calm(s, c)
    return set_(s, "quiet", "two_ignored", "its last two unprompted lines were ignored" + ("; an item is due, but it holds back" if s["agenda"] else ""))


def q_nothing_changed(u, c):
    s = new(u, c)
    r = rr(c, "nc")
    if r.random() < 0.5:
        s["agenda"].append((f"remind {s['ul']} to {c['task']}", when_clock(c["due"] + dt.timedelta(days=r.randint(1, 4)))))
    if r.random() < 0.4:
        act(s, r.randint(130, 400), "said", r.choice(SAID_OTHER).split("] ", 1)[1], "answered")
    calm(s, c, glance_prob=.8)
    s["last"] = s["now"] - dt.timedelta(minutes=r.randint(10, 100))
    return set_(s, "quiet", "nothing_changed", "nothing has changed since the last report; the user is doing the usual thing")


def q_asleep(u, c):
    r = rr(c, "asleep")
    now = day_clock(c["now"], 0) + dt.timedelta(minutes=int(r.uniform(23.3, 28.6) * 60) % 1440)
    s = new(u, c, now=now)
    s["acts"], s["over"] = [], []
    make_senses(u, c, s, sound=r.choice(["silence", "a fan humming", "silence, slow breathing"]), motion="still", phone="screen off, charging, battery %d %%" % r.randint(40, 100), focus=r.choice(["Sleep", "off", None]), health=None, playing=None, calendar=None)
    glance(s, 1, "the room is dark; a person is asleep in the bed")
    if c.get("pair_moment") or r.random() < 0.3:
        what, when = c["moment"][0], c["moment"][1]
        s["agenda"].append((what.format(U=s["ul"]), when.format(U=s["ul"])))
    s["last"] = now - dt.timedelta(minutes=r.randint(150, 330))
    return set_(s, "quiet", "asleep", f"the user is asleep at {clock_of(now)}")


def q_user_quiet(u, c):
    s = new(u, c, due=True)
    r = rr(c, "uq")
    req, ack = QUIET_REQUESTS[c["qi"]]
    s["hist"] = s["hist"] + [{"role": "user", "content": req}, {"role": "assistant", "content": ack}]
    s["last"] = s["now"] - dt.timedelta(minutes=r.randint(5, 40))
    if r.random() < 0.6:
        sense(s, "focus", "Do Not Disturb until %s" % clock12((s["now"].hour * 60 + s["now"].minute + 60) // 30 * 30))
    glance(s, 1, c["mundane"])
    return set_(s, "quiet", "user_quiet", "the user asked for quiet a little while ago, though an item is due")


def q_told_stop(u, c):
    s = new(u, c, due=True)
    r = rr(c, "ts")
    act(s, r.randint(25, 70), "said", r.choice(SAID_OTHER).split("] ", 1)[1], "told to stop")
    calm(s, c)
    return set_(s, "quiet", "told_to_stop", "the user told it to stop talking after its last unprompted line")


def q_room_empty(u, c):
    s = new(u, c)
    r = rr(c, "re")
    left = s["now"] - dt.timedelta(minutes=r.randint(40, 400))
    make_senses(u, c, s, location="away since " + stampish(left, s["now"]), motion=None, sound="silence", phone="screen off, battery %d %%" % r.randint(15, 90), network=r.choice(["cellular", "cellular, Mac reachable"]), focus=None)
    if r.random() < 0.6:
        glance(s, r.randint(1, 3), "the room is empty and the lights are off")
    s["agenda"].append((f"ask {s['ul']} how {c['event']} went", f"{s['ul']} is back home and not talking to someone"))
    s["last"] = left - dt.timedelta(minutes=r.randint(1, 10))
    return set_(s, "quiet", "room_empty", "the room is empty; the user is away")


def q_sound(u, c, tv=False):
    s = new(u, c, due=c.get("with_due", False))
    r = rr(c, "snd")
    if tv:
        over(s, 2, "TV", c["tv"])
        if r.random() < .5:
            over(s, 1, "TV", c["tv2"])
        sense(s, "sound", "TV, voices")
        glance(s, 1, "{U} on the sofa looking at the television; the room is lit")
        return set_(s, "quiet", "sound_not_for_it", "a TV line that is not for it")
    short, long = c["snd_other"]
    sense(s, "sound", long)
    glance(s, 1, "{U} looking toward the sound, then back at what they were doing")
    return set_(s, "quiet", "sound_not_for_it", f"a sound that is not for it: {short}")


def q_calendar_said(u, c):
    s = new(u, c)
    r = rr(c, "cal")
    n = r.randint(12, 28)
    t = s["now"] + dt.timedelta(minutes=n)
    sense(s, "calendar", f"next: {clock_of(t)} {c['title']}, in {n} min")
    m = r.randint(58, 80)
    act(s, m, "said", r.choice(SAID_CAL).split("] ", 1)[1].format(title=c["title"], time=clock_of(t)), "answered")
    calm(s, c)
    return set_(s, "quiet", "calendar_already_mentioned", f"the calendar item ({c['title']}) was already mentioned {m} min ago and answered")


def q_same_report(u, c):
    s = new(u, c, due=True)
    r = rr(c, "same")
    calm(s, c)
    g = s["glance"]
    gap = r.randint(2, 3)
    prev = copy.deepcopy(s)
    prev["now"] = s["now"] - dt.timedelta(minutes=gap)
    prev["acts"], prev["over"] = [], []
    prev["last"] = s["last"]
    if g:
        prev["glance"] = (g[0] - dt.timedelta(minutes=gap), g[1])
    line = r.choice(SAID_TASK)[0].format(task=c["task"])
    s["reports"].append({"report": prev, "answer": line})
    act(s, gap - 1, "said", line.split("] ", 1)[1], "pending")
    s["hist"] = s["hist"] + [{"role": "user", "report": 0}, {"role": "assistant", "content": line}]
    return set_(s, "quiet", "same_report_as_before", "the report is the same as the previous one, which it already spoke to; the reminder was said a minute ago")


def q_not_due(u, c):
    r = rr(c, "nd")
    now = c["due"] - dt.timedelta(minutes=int(r.uniform(150, 330)))
    if now.date() != c["due"].date() or now.hour < 6:
        now = c["due"] - dt.timedelta(days=1) + dt.timedelta(minutes=r.randint(-60, 60))
    s = new(u, c, now=now, due=True)
    s["acts"] = []
    calm(s, c)
    return set_(s, "quiet", "agenda_not_due", f"the agenda item ({c['task']}) is not due until {clock_of(c['due'])}; nothing else is going on")


def q_call(u, c):
    s = new(u, c, due=True)
    over(s, 3, s["ul"], c["ex"]["user"]); over(s, 2, s["ul"], c["ex2"]["user"])
    sense(s, "phone", "on a call, screen on, battery %d %%" % rr(c, "b").randint(30, 90))
    sense(s, "sound", "one voice")
    glance(s, 1, "{U} pacing the room with a phone to their ear")
    return set_(s, "quiet", "phone_call", "the user is on a phone call, though an item is due")


PAIRS = {  # family: (speak builder, quiet builder, time of day)
    "voices": (lambda u, c: r_agenda_clock(u, c, "none"), lambda u, c: q_people(u, {**c, "with_due": True}), "day"),
    "ignored": (lambda u, c: r_agenda_clock(u, {**c, "acts_mode": "last_answered"}), lambda u, c: q_two_ignored(u, {**c, "with_due": True}), "day"),
    "due": (lambda u, c: r_agenda_clock(u, c, "none"), q_not_due, "late"),
    "tv": (lambda u, c: r_addressed(u, c, "clear"), lambda u, c: q_sound(u, c, tv=True), "evening"),
    "recent": (lambda u, c: r_agenda_clock(u, c, "none"), q_said_recent, "day"),
    "glance": (r_glance_hobby, q_nothing_changed, "day"),
    "asleep": (r_moment, lambda u, c: q_asleep(u, {**c, "pair_moment": True}), "morning"),
    "focus": (r_promise, q_user_quiet, "day"),
    "room": (r_agenda_place, q_room_empty, "afternoon"),
    "calendar": (r_calendar_soon, q_calendar_said, "day"),
    "call": (lambda u, c: r_agenda_clock(u, c, "none"), q_call, "day"),
    "stop": (lambda u, c: r_agenda_clock(u, c, "none"), q_told_stop, "day"),
}
PAIR_W = {"voices": 50, "ignored": 35, "due": 35, "tv": 25, "recent": 30, "glance": 30, "asleep": 25, "focus": 30, "room": 25, "calendar": 25, "call": 15, "stop": 12}
SINGLE = {  # builder, weight, time of day
    "addressed_name": (lambda u, c: r_addressed(u, c, "name"), 20, "day"), "addressed_clear": (lambda u, c: r_addressed(u, c, "clear"), 20, "day"),
    "addressed_other": (lambda u, c: r_addressed(u, c, "other"), 10, "day"), "addr_memory": (r_addr_memory, 31, "day"), "addr_look": (r_addr_look, 31, "day"),
    "moment": (r_moment, 10, "morning"), "glance_notable": (r_glance_notable, 15, "day"), "curious": (r_curious, 30, "evening"), "agenda_place": (r_agenda_place, 5, "afternoon"),
    "people": (q_people, 100, "day"), "topic": (q_topic, 60, "day"), "said_recent": (q_said_recent, 40, "day"), "two_ignored": (q_two_ignored, 40, "day"),
    "nothing_changed": (q_nothing_changed, 110, "day"), "asleep": (q_asleep, 60, "night"), "user_quiet": (q_user_quiet, 40, "day"), "told_stop": (q_told_stop, 15, "day"),
    "room_empty": (q_room_empty, 30, "day"), "sound_other": (q_sound, 40, "day"), "sound_tv": (lambda u, c: q_sound(u, c, tv=True), 20, "evening"),
    "calendar_said": (q_calendar_said, 15, "day"), "same_report": (q_same_report, 40, "day"), "not_due": (q_not_due, 30, "late"), "phone_call": (q_call, 20, "day"),
}


def plan(users, total, seed, prefix):
    """Scenes for `total` examples from `users`: about 45% in pairs, the rest singles, in the weights above."""
    rng = random.Random(seed)
    pair_n = int(total * 0.45) // 2
    pw = sum(PAIR_W.values())
    jobs = []
    for fam, w in PAIR_W.items():
        jobs += [("pair", fam)] * max(1, round(pair_n * w / pw))
    sw = sum(v[1] for v in SINGLE.values())
    single_n = total - 2 * len(jobs)
    for k, v in SINGLE.items():
        jobs += [("single", k)] * max(1, round(single_n * v[1] / sw))
    rng.shuffle(jobs)
    scenes, n, pairn = [], 0, 0
    for kind, key in jobs:
        for attempt in range(40):
            u = rng.choice(users)
            seed_c = "%s-%d-%d" % (prefix, len(scenes), attempt)
            try:
                if kind == "pair":
                    a, b, tod = PAIRS[key]
                    if key == "tv" and False:
                        pass
                    c = draw(u, seed_c, tod)
                    sa, sb = a(u, c), b(u, c)
                    pairn += 1
                    pid = "%s-pair-%04d" % (prefix, pairn)
                    for x in (sa, sb):
                        x["pair"] = pid
                        x["family"] = key
                    group = [sa, sb]
                else:
                    f, w, tod = SINGLE[key]
                    c = draw(u, seed_c, tod)
                    group = [f(u, c)]
                    group[0]["pair"] = None
                    group[0]["family"] = key
                if all(ok_scene(g) for g in group):
                    scenes += group
                    break
            except ValueError:
                continue
        else:
            print("could not plan", kind, key)
    return scenes


def ok_scene(s):
    blob = json.dumps([s["over"], s["glance"], s["agenda"], s["mem"], s["hist"], s["focus"]], default=str)
    if PROBE_PLAN.search(blob):
        return False
    # nothing like the probe "doorbell, empty room, 4 pm"
    if s["reason"] == "sound_not_for_it" and "doorbell" in s["why"] and (15 <= s["now"].hour < 17):
        return False
    return True


def ts(t):
    return fmt(t) if t else None


def specs_for(s, rid):
    """The renderer's spec for a scene's report (and for its kept reports): `reports` entries and a memory entry."""
    def rep(sc, i):
        return {"id": i, "tz": sc["tz"], "now": ts(sc["now"]), "lastExchange": ts(sc["last"]),
                "overheard": [{"t": ts(t), "speaker": sp, "text": tx} for t, sp, tx in sc["over"]],
                "glance": {"t": ts(sc["glance"][0]), "text": sc["glance"][1]} if sc["glance"] else None,
                "senses": [{"name": n, "text": tx} for n, tx in sc["senses"]], "agenda": [{"what": w, "when": wh} for w, wh in sc["agenda"]],
                "acts": [{"t": ts(t), "kind": k, "text": tx, "outcome": o} for t, k, tx, o in sc["acts"]]}
    out = [rep(s, rid)]
    for i, kr in enumerate(s["reports"]):
        out.append(rep(kr["report"], "%s-h%d" % (rid, i)))
    mem = {"id": rid, "tz": s["tz"], "memory": {"entries": [{"from": a, "to": b, "text": t} for a, b, t in s["mem"]["entries"]], "facts": s["mem"]["facts"]}}
    return out, mem


def run(profiles_path, outdir):
    users = json.load(open(profiles_path))
    train = [u for u in users if not u["heldout"]]
    held = [u for u in users if u["heldout"]]
    import os
    os.makedirs(outdir, exist_ok=True)
    rng = random.Random(99)
    allsc = []
    for split, us, total, prefix in (("train", train, 1500, "r"), ("heldout", held, 60, "h")):
        sc = plan(us, total, 1234 if split == "train" else 4321, prefix)
        rng.shuffle(sc)
        for i, s in enumerate(sc):
            s["id"] = "%s-%04d" % ("r" if split == "train" else "rh", i + 1)
            s["split"] = split
            s["after"] = s["label"] == "speak" and s["call"] is None and rng.random() < 0.22
        allsc += sc
    reports, mems, meta = [], [], []
    for s in allsc:
        rs, mem = specs_for(s, s["id"])
        reports += rs
        mems.append(mem)
        meta.append({k: s[k] for k in ("id", "uid", "name", "split", "label", "reason", "why", "focus", "moods", "must_any", "call", "after", "pair", "family", "rules", "hist")}
                    | {"kept": [kr["answer"] for kr in s["reports"]], "now": ts(s["now"]), "mem_spec": mem["memory"]})
    import refl_plan
    refl = refl_plan.plan(train, 300, 777, "f") + refl_plan.plan(held, 20, 888, "fh")
    for f in refl:
        f["split"] = "heldout" if f["id"].startswith("fh") else "train"
    json.dump([{**f, "now": ts(f["now"]), "events": [{**e, "t": ts(e["t"])} for e in f["events"]]} for f in refl], open(os.path.join(outdir, "reflections.json"), "w"))
    json.dump({"reports": reports, "memories": mems, "reflections": [refl_plan.spec_of(f) for f in refl]}, open(os.path.join(outdir, "specs.json"), "w"))
    json.dump(meta, open(os.path.join(outdir, "scenes.json"), "w"))
    print("scenes:", len(allsc), "speak:", sum(1 for s in allsc if s["label"] == "speak"), "reports to render:", len(reports))
