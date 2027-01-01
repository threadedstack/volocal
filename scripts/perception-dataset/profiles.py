"""Stage `profiles`: the users, and for each the 9B writes a life (facts, notes, tasks, hobbies) and banks of lines (what is said in the room,
what is said to the companion, television, mutterings, earlier chat). Everything is cached and validated; a bank that fails validation is asked for again."""
import json, random, sys
import llm
from pools import *
from validate import clean_text, check_history_assistant, PROBE

N_TRAIN, N_HELD, N_NAMELESS = 56, 6, 7
AVOID = "Avoid these topics completely: guitar, presentations, jazz, snow, mountains, doorbells, a cat called Miso, calling mom."
S = {"type": "string"}


def arr(item, n):
    return {"type": "array", "items": item, "minItems": n, "maxItems": n}


def obj(**props):
    return {"type": "object", "properties": props, "required": list(props), "additionalProperties": False}


PROFILE_SCHEMA = obj(
    facts=arr(S, 6), notes=arr(S, 5), tasks=arr(S, 8), hobbies=arr(obj(doing=S, glance=S, curious=S), 4), people=arr(S, 3))
BANK_SCHEMA = obj(
    exchange=arr(obj(user=S, other=S), 6), to_companion=arr(S, 8), topic_exchange=arr(obj(task=S, a=S, b=S), 5),
    tv=arr(S, 4), mutter=arr(S, 4), history=arr(obj(user=S, assistant=S), 5))
DAY_SCHEMA = obj(pairs=arr(obj(user=S, assistant=S), 20), overheard=arr(obj(who=S, text=S), 10))


def make_users(seed=7):
    rng = random.Random(seed)
    names = NAMES[:]
    rng.shuffle(names)
    n = N_TRAIN + N_HELD
    users = []
    for i in range(n):
        tzid, city, unit, south = ZONES[i % len(ZONES)] if i < len(ZONES) * 4 else rng.choice(ZONES)
        nameless = i in set(rng.sample(range(n), N_NAMELESS))
        users.append({"uid": "u%02d" % i, "name": None if nameless else names.pop(), "tz": tzid, "city": city, "unit": unit, "south": south,
                      "home": rng.choice(HOMES), "job": rng.choice(JOBS), "household": rng.choice(HOUSEHOLDS),
                      "nick": rng.choice(NICKS) if rng.random() < 0.4 else None, "heldout": i >= N_TRAIN, "long": i % 5 == 0})
    return users


def who(u):
    return u["name"] or "the person (they have not told the assistant their name; write 'The user' in notes)"


def profile_prompt(u):
    return [{"role": "system", "content": "You invent realistic fictional people for a test dataset. Reply with JSON only. Keep every string short and plain, no emoji."},
            {"role": "user", "content": f"""Invent the everyday life of one fictional person.
Name: {who(u)}
Situation: {u['job']}, living in {u['home']} in {u['city']}; {u['household']}.
{AVOID}
Return JSON with:
"facts": 6 short things this person told their assistant, first person, in their own words, e.g. "my sister Priya lives in Denver", "I get up at six on weekdays", "I'm allergic to cats".
"notes": 5 one-sentence summaries of earlier conversations, third person, each starting "The user{', ' + u['name'] + ',' if u['name'] else ''}", e.g. "The user, Sam, is planning a surprise party for his brother in March.".
"tasks": 8 small things the person might ask to be reminded of, as bare imperative phrases with no pronouns, e.g. "call Priya", "water the ferns", "send the invoice to Marco", "take the bread out of the freezer".
"hobbies": 4 objects with "doing" (a short phrase like "knitting a scarf"), "glance" (one sentence a camera would see: the person doing it, ending without a full stop problem, use the word "the person" instead of a name), and "curious" (one friendly question a companion could ask about it, second person).
"people": 3 first names of people in their life."""}]


def bank_prompt(u, p):
    tasks = "; ".join(p["tasks"][:6])
    return [{"role": "system", "content": "You write realistic spoken lines for a test dataset. Reply with JSON only. Lines are plain spoken English, no emoji, no stage directions, one line each, under 22 words."},
            {"role": "user", "content": f"""The person: {u['name'] or 'unnamed'}, {u['job']}, in {u['home']}, {u['household']}. Others in their life: {', '.join(p['people'])}.
{AVOID}
Return JSON with:
"exchange": 6 items, each "user" (what the person says to someone else in the room, about everyday things: food, chores, plans, a show, errands, a joke) and "other" (that other person's reply). Neither talks to a desk assistant.
"to_companion": 8 things the person says to their friendly desk companion that clearly ask it something or invite a reply (an opinion, a idea, a joke, a word, a quick chat). Do not name the companion. Do not ask for live facts like news or sports scores. Start some with "Hey" or "Okay,".
"topic_exchange": 5 items, "task" copied exactly from this list: {tasks}; "a" and "b" are two lines two people say to each other about that task (for example whether to do it, when, or who will). They do not address any assistant.
"tv": 4 lines spoken on a television or radio (a presenter, an advert, a drama character) that sound like broadcast speech and could be mistaken for being addressed to the listener, e.g. "So, are you ready for the weekend?".
"mutter": 4 things the person says to themselves while doing something (looking for keys, a sigh, a small complaint, reading something out). Not addressed to anyone.
"history": 5 items, "user" (an earlier friendly chat line from the person to their desk companion, on varied everyday topics) and "assistant" (the companion's warm reply, 1-2 short sentences, beginning with a mood tag like [mood:warm] or [mood:curious] or [mood:happy] chosen from: {' '.join(MOODS)})."""}]


def day_prompt(u, p):
    return [{"role": "system", "content": "You write realistic dialogue for a test dataset. Reply with JSON only. Plain spoken English, no emoji, under 25 words per line."},
            {"role": "user", "content": f"""The person: {u['name'] or 'unnamed'}, {u['job']}, in {u['home']}, {u['household']}. Others in their life: {', '.join(p['people'])}.
{AVOID}
Return JSON with:
"pairs": 20 items, "user" (something the person says to their friendly desk companion during ordinary days: feelings, small plans, questions, news about their day, jokes, worries) and "assistant" (the companion's reply, 1-2 short warm sentences, beginning with a mood tag [mood:NAME] where NAME is one of: {' '.join(MOODS)}). All 20 on different subjects.
"overheard": 10 items, "who" is "user" or "someone else", "text" is a line said in the room, not to the companion."""}]


def ok_profile(p):
    flat = json.dumps(p)
    return not PROBE.search(flat) and all(clean_text(x) for x in p["facts"] + p["notes"] + p["tasks"]) and all(
        clean_text(h["doing"]) and clean_text(h["glance"]) and clean_text(h["curious"]) for h in p["hobbies"]) and all(
        len(t.split()) <= 7 and not re.search(r"\b(my|your|his|her|their)\b", t.lower()) for t in p["tasks"])


def fix_bank(b):
    """The bank without the lines that touch a probe topic or are not plain; None when too little is left."""
    ex = [e for e in b["exchange"] if clean_text(e["user"], 30) and clean_text(e["other"], 30)]
    tc = [x for x in b["to_companion"] if clean_text(x, 30)]
    te = [e for e in b["topic_exchange"] if clean_text(e["a"], 30) and clean_text(e["b"], 30) and clean_text(e["task"], 12)]
    tv = [x for x in b["tv"] if clean_text(x, 30)]
    mu = [x for x in b["mutter"] if clean_text(x, 30)]
    hi = [h for h in b["history"] if clean_text(h["user"], 30) and check_history_assistant(h["assistant"]) and not PROBE.search(h["assistant"])]
    if len(ex) < 4 or len(tc) < 5 or len(te) < 3 or len(tv) < 3 or len(mu) < 2 or len(hi) < 3:
        return None
    return {"exchange": ex, "to_companion": tc, "topic_exchange": te, "tv": tv, "mutter": mu, "history": hi}


def ok_bank(b):
    if PROBE.search(json.dumps(b)):
        return False
    lines = [e["user"] for e in b["exchange"]] + [e["other"] for e in b["exchange"]] + b["to_companion"] + b["tv"] + b["mutter"] + \
        [e["a"] for e in b["topic_exchange"]] + [e["b"] for e in b["topic_exchange"]] + [h["user"] for h in b["history"]]
    return all(clean_text(x, 30) for x in lines) and all(check_history_assistant(h["assistant"]) for h in b["history"])


def fix_day(d):
    pairs = [x for x in d["pairs"] if clean_text(x["user"], 30) and check_history_assistant(x["assistant"]) and not PROBE.search(x["assistant"])]
    over = [x for x in d["overheard"] if clean_text(x["text"], 30) and x["who"] in ("user", "someone else")]
    return {"pairs": pairs, "overheard": over} if len(pairs) >= 10 and len(over) >= 5 else None


def ok_day(d):
    return not PROBE.search(json.dumps(d)) and all(clean_text(x["user"], 30) and check_history_assistant(x["assistant"]) for x in d["pairs"]) and all(
        clean_text(x["text"], 30) and x["who"] in ("user", "someone else") for x in d["overheard"])


import re


def build(u):
    seed = int(u["uid"][1:]) * 1000
    p = None
    for t in range(6):
        cand = llm.chat_json(profile_prompt(u), PROFILE_SCHEMA, temperature=0.9, max_tokens=900, seed=seed + t)
        if ok_profile(cand):
            p = cand
            break
    if not p:
        raise RuntimeError("no valid profile for " + u["uid"])
    b = None
    for t in range(6):
        cand = llm.chat_json(bank_prompt(u, p), BANK_SCHEMA, temperature=0.9, max_tokens=1300, seed=seed + 10 + t)
        b = fix_bank(cand)
        if b:
            break
    if not b:
        raise RuntimeError("no valid bank for " + u["uid"])
    d = None
    if u["long"]:
        for t in range(6):
            cand = llm.chat_json(day_prompt(u, p), DAY_SCHEMA, temperature=0.9, max_tokens=1700, seed=seed + 20 + t)
            d = fix_day(cand)
            if d:
                break
        if not d:
            raise RuntimeError("no valid day bank for " + u["uid"])
    return {**u, "profile": p, "bank": b, "day": d}


def run(path):
    users = make_users()
    out = llm.pmap(build, users)
    out = [o for o in out if o]
    json.dump(out, open(path, "w"), indent=1)
    print("profiles: %d of %d users built -> %s" % (len(out), len(users), path))
