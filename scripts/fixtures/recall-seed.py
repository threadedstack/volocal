#!/usr/bin/env python3
"""Data and checks of validation/t03.sh (automatic recall).
  seed                          -> timeline_seed arguments: the saved turns, some of them the facts asked for later
  probes                        -> recall_probe arguments: paraphrases, exact words, then unrelated utterances
  phone <probes.json> <out>     -> the phone's scores and decisions against docs/ai/evidence/T03/calibration.json (same embedder id)
  local <evidence dir>          -> checks the passes with the chat model on the phone
  timebound <evidence dir>      -> checks the block against the wait the user sets (time bound, plan item 11)
  remote <evidence dir>         -> checks the passes with the Mac server
"""
import json, pathlib, statistics, sys
sys.dont_write_bytecode = True

PAIRS = [
    ("My sister Dana's wedding is on June 14.", "I'll remember that."),
    ("The garage door code is 4471.", "Noted."),
    ("I ran into my old neighbour Zbigniew at the market today and he gave me his new phone number, 555 0142.", "Nice to catch up with an old neighbour."),
    ("I can't stand cilantro, it tastes like soap to me.", "No cilantro for you, got it."),
    ("My dog is called Biscuit and he is a three year old beagle.", "Biscuit sounds adorable."),
    ("I started a new job at the hospital as a night nurse.", "Congratulations on the new job."),
    ("My dentist appointment is next Tuesday at nine.", "I hope it goes well."),
    ("We are flying to Lisbon in March for our anniversary.", "Lisbon is lovely in spring."),
    ("I'm training for a half marathon in October.", "That takes dedication."),
    ("My favourite band is Radiohead.", "Great taste."),
    ("My landlord is raising the rent by two hundred dollars.", "That's frustrating."),
    ("I'm allergic to penicillin.", "That's important to know."),
    ("My car is a blue Subaru Outback from 2015.", "A sturdy car."),
    ("Tell me something interesting about octopuses.", "They have three hearts."),
    ("What's a good way to fall asleep faster?", "Try keeping the room cool and dark."),
    ("I watched a documentary about volcanoes last night.", "Volcanoes are fascinating."),
    ("The weather has been so rainy this week.", "Rain can be cosy though."),
    ("I think I'll make pasta for dinner.", "Pasta is always a good choice."),
    ("How far away is the moon?", "About 384,000 kilometres."),
    ("I'm feeling pretty tired today.", "Rest when you can."),
    ("Do you like jazz?", "I enjoy the improvisation in it."),
]
# The questions of the turns in t03.sh and the word each reply has to hold.

PLAIN_TURNS = ["Tell me a joke.", "What's the capital of Australia?", "Why is the sky blue?"]
ASK = [("What number opens the garage?", "4471"), ("What do I call my beagle?", "biscuit"), ("Is there a food I can't stand?", "cilantro")]
RELATED = [a for a, _ in ASK] + [
    "When is Dana getting married?", "What's the code for the garage?", "Which herb do I hate?", "What's my dog's name?", "Where do I work now?",
    "When do I see the dentist?", "Where are we going for our anniversary?", "What race am I training for?", "Which band do I love?",
    "How much is my rent going up?", "What medicine am I allergic to?", "What kind of car do I drive?", "Is my sister's wedding in the summer?",
    "Can you suggest a recipe without the herb I dislike?", "Should I take Biscuit for a walk?"]
# Exact names and numbers asked alone: the words are the only thing they share with the saved turn, so the text branch decides.
EXACT = [("What's Zbigniew's number?", "0142"), ("Zbigniew?", "0142"), ("4471", "4471"), ("Biscuit", "biscuit"), ("Radiohead?", "radiohead"),
         ("penicillin", "penicillin"), ("Lisbon", "lisbon"), ("Subaru Outback", "subaru"), ("cilantro", "cilantro"), ("code", "4471")]
# The first ten are the "ten unrelated turns" that must recall nothing; the rest are recorded with them.
UNRELATED = [
    "Tell me a joke.", "What's the capital of Australia?", "How do airplanes stay in the air?", "Can you count to ten?", "What should I read next?",
    "Explain how a rainbow forms.", "Sing me a song.", "What's two plus two?", "Why is the sky blue?", "What time zone is Tokyo in?",
    "I'm bored.", "Good morning!", "How many legs does a spider have?", "I love sunny days.", "Let's play a game.", "Do you ever get lonely?",
    "That's really funny.", "How do you make pancakes?", "What is a black hole?", "I had a long day at work."]

def saved():
    """Every saved turn, oldest first, as (role, text, daysAgo)."""
    out = []
    for i, (u, a) in enumerate(PAIRS):
        out += [("user", u, 20 - i * 0.5), ("assistant", a, 20 - i * 0.5)]
    return out

fails = 0
def check(ok, what):
    global fails
    print(("PASS " if ok else "FAIL ") + what)
    if not ok: fails += 1

def load(path):
    d = json.load(open(path))
    return d.get("result", d)

CALIBRATION = pathlib.Path(__file__).resolve().parents[2] / "docs/ai/evidence/T03/calibration.json"

def predicted(query):
    """The calibration's decision for a query (cosine or text cut on the Mac's scores); None when a score sits within reach of a cut."""
    cal = json.load(open(CALIBRATION))
    q = next((q for q in cal["queries"] if q["query"] == query), None)
    if q is None: return None
    ct, tt = cal["cosineThreshold"], cal["textThreshold"]
    if abs(q["bestCosine"] - ct) <= 0.02 or abs(q["bestTextScore"] - tt) <= 0.1: return None
    return q["bestCosine"] >= ct or q["bestTextScore"] >= tt

def phone(src, dst):
    """The phone's own scores for every calibration query, against the Mac's: the same embedding model, the same cuts."""
    cal = json.load(open(CALIBRATION))
    reports = load(src)["reports"]
    queries = cal["queries"]
    check(len(reports) == len(queries) and [r["query"] for r in reports] == [q["query"] for q in queries], "the phone probed the calibration's queries")
    check(all(r["embedder"] == cal["embedder"]["id"] for r in reports), f"the phone's search model is the one calibrated ({cal['embedder']['id']})")
    check(all(r["cosineThreshold"] == cal["cosineThreshold"] and abs(r["textThreshold"] - cal["textThreshold"]) < 1e-9 for r in reports), "the app holds the calibrated cuts")
    ct, tt = cal["cosineThreshold"], cal["textThreshold"]
    rows, wrong, off = [], [], []
    for q, r in zip(queries, reports):
        cos = max((c.get("cosine", 0.0) for c in r["candidates"]), default=0.0)
        text = max((c.get("textScore", 0.0) for c in r["candidates"]), default=0.0)
        # A query whose Mac scores sit within 0.02 of a cut can fall either side on the phone; the rest must agree.
        clear = abs(q["bestCosine"] - ct) > 0.02 and abs(q["bestTextScore"] - tt) > 0.1
        predicted = q["bestCosine"] >= ct or q["bestTextScore"] >= tt
        if clear and (r["used"] > 0) != predicted: wrong.append(q["query"])
        if cos and abs(cos - q["bestCosine"]) > 0.02 and cos == max(c.get("cosine", 0.0) for c in r["candidates"]): off.append((q["query"], round(cos, 3), q["bestCosine"]))
        rows.append({"query": q["query"], "kind": q["kind"], "phoneCosine": round(cos, 3), "macCosine": q["bestCosine"], "phoneText": round(text, 3), "macText": q["bestTextScore"],
                     "block": r["used"] > 0, "reason": (r["candidates"][0].get("reason") if r["candidates"] else None), "totalMs": round(r["totalMs"], 1)})
    check(not wrong, f"the phone's decision for each query not within reach of a cut agrees with the calibration's {wrong}")
    check(not off, f"the phone's best cosine is within 0.02 of the calibration's {off}")
    unrelated = [x for x in rows if x["kind"] == "unrelated"]
    for x in unrelated:
        want = predicted(x["query"])
        if want is not None: check(x["block"] == want, f"unrelated \"{x['query']}\": {'a block' if x['block'] else 'no block'} as the calibration decides")
    print(f"REPORT unrelated utterances that got a block: {[x['query'] for x in unrelated if x['block']]}")
    # PART-A-PENDING: the name that only the text branch rescues. Until the gate rule is decided this is the word \"code\", asked alone
    # (cosine below the cut, text score above it); a name inside a saved turn replaces it when the rule decided by part A rescues one.
    code = next(x for x in rows if x["query"] == "code")
    check(code["block"] and code["reason"] == "text" and code["phoneCosine"] < ct, f"the word \"code\" asked alone (cosine {code['phoneCosine']} < {ct}) is recalled through the text branch ({code['phoneText']} >= {tt})")
    asked = [r for r in reports if r["query"] in [q for q, _ in ASK]]
    for (q, fact), r in zip(ASK, asked):
        check(fact in r["block"].lower(), f"asked \"{q}\": the block holds the saved turn ({r['tokens']} tokens, ceiling {r['ceiling']})")
    json.dump({"embedder": cal["embedder"]["id"], "cosineThreshold": ct, "textThreshold": tt, "queries": rows}, open(dst, "w"), indent=1)

def turns(ev, name, kind):
    return [load(f"{ev}/{name}-{kind}-{i}.json") for i in range(3)]

def moods(ev, name, n):
    rows = load(f"{ev}/{name}-rows.json")["rows"][-n:]
    users = [r for r in rows if r["role"] == "user"]
    check(all("[Facts you remember" not in r["text"] and "[End of memory]" not in r["text"] for r in users) and len(users) == n // 2, f"{name}: the saved user turns hold only the user's words")
    replies = [r for r in rows if r["role"] == "assistant"]
    check(len(replies) == n // 2 and all(r.get("mood") for r in replies), f"{name}: every reply carries a mood ({[r.get('mood') for r in replies]})")

def local(ev):
    on_ask, on_plain = turns(ev, "02-on", "ask"), turns(ev, "02-on", "plain")
    off_ask, off_plain = turns(ev, "03-off", "ask"), turns(ev, "03-off", "plain")
    for (q, fact), t in zip(ASK, on_ask):
        rec = t["recall"]
        check(t["backend"] == "local" and fact in t["reply"].lower() and rec["used"] > 0 and rec["tokens"] <= rec["ceiling"],
              f"phone model, recall on, \"{q}\": the reply holds \"{fact}\" (block {rec.get('tokens')} tokens, ceiling {rec.get('ceiling')} of {rec.get('freeCells')} free cells)")
    for (q, fact), t in zip(ASK, off_ask):
        check(fact not in t["reply"].lower() and t["recall"].get("skipped") == "off", f"phone model, recall off, \"{q}\": the reply does not hold \"{fact}\"")
    exact_on, exact_off = load(f"{ev}/02-exact-on.json"), load(f"{ev}/03-exact-off.json")
    check(exact_on["backend"] == "local" and "4471" in exact_on["recall"]["block"] and exact_on["recall"]["candidates"][0].get("reason") == "text",
          "the word \"code\" asked alone is recalled through the text branch: the turn's block holds 4471")
    check(exact_off["recall"].get("skipped") == "off" and not exact_off["recall"].get("block"), "the same word with recall off: no block")
    for q, t in zip(PLAIN_TURNS, on_plain):
        want = predicted(q)
        check(want is None or (t["recall"]["used"] > 0) == want, f"phone model, unrelated turn \"{q}\": {'a block' if t['recall']['used'] else 'no block'} as the calibration decides")
    recurrent = on_plain[1]["prefix"]["recurrent"]
    for i in (1, 2):   # plain turn i comes right after asking turn i-1
        before, after = on_ask[i - 1]["prefix"], on_plain[i]["prefix"]
        if recurrent:
            # The checkpoint at the end of the recall turn's user message: the next turn restores it and reads the reply and its own
            # question only. What is read again is the reply and the template markers after the user message (30 tokens allowed for the markers).
            reads_block = after["reused"] < before["total"] - 30
            check(after["mode"] == "checkpoint" and not reads_block,
                  f"the turn after recall turn {i} does not read the block again (reused {after['reused']} of the recall turn's {before['total']} prompt tokens)")
        else:
            check(after["mode"] != "full" and after["reused"] >= before["total"],
                  f"the turn after recall turn {i} reuses its prompt in full (reused {after['reused']} of {after['total']}, the recall turn's prompt was {before['total']})")
    ft = lambda ts: statistics.median(t["firstTokenMs"] for t in ts)
    print(f"REPORT first token, nothing recalled: {ft(on_plain[:1]):.0f} ms with recall on, {ft(off_plain[:1]):.0f} ms with it off")
    print(f"REPORT first token, the turn after a recall turn: {ft(on_plain[1:]):.0f} ms on, {ft(off_plain[1:]):.0f} ms off")
    print(f"REPORT first token, a turn with a block: {ft(on_ask):.0f} ms on, {ft(off_ask):.0f} ms off")
    moods(ev, "02-on", 12)
    json.dump({"firstTokenMs": {"afterRecallOn": ft(on_plain[1:]), "afterRecallOff": ft(off_plain[1:]), "askOn": ft(on_ask), "askOff": ft(off_ask)},
               "blockTokens": [t["recall"]["tokens"] for t in on_ask],
               "recallMs": [round(t["recall"]["totalMs"], 1) for t in on_plain + on_ask]}, open(f"{ev}/local-summary.json", "w"), indent=1)

# One question about two saved facts: both exchanges are hits, so the wait decides how many of them the block holds.
BOTH = "What do I call my beagle, and what number opens the garage?"

def smallwait(one_path, big_path):
    """The wait that fits one exchange but not both: the middle between their measured block sizes, at the measured read speed."""
    one, big = load(one_path), load(big_path)
    print(round((one["tokens"] + big["tokens"]) / 2 / big["readSpeed"], 3))

def timebound(ev, name="05"):
    big, small = load(f"{ev}/{name}-big.json"), load(f"{ev}/{name}-small.json")
    v, wait_small = small.get("readSpeed"), small.get("waitSeconds")
    check(big["used"] >= 4, f"{name}: a long wait: the block holds both exchanges ({big['used']} lines, {big['tokens']} tokens of {big['ceiling']})")
    if not v:
        check(small["ceiling"] == small["freeCells"] and small["used"] == big["used"], f"{name}: no read speed measured yet: only the free cells bound the block")
        return
    limit = int(v * wait_small)
    check(small["ceiling"] == min(small["freeCells"], limit), f"{name}: the ceiling is the smaller of the free cells ({small['freeCells']}) and {v:.0f} tok/s x {wait_small} s")
    check(0 < small["used"] < big["used"] and small["tokens"] <= limit, f"{name}: a short wait: fewer hits ({small['used']} of {big['used']} lines), {small['tokens']} tokens, at most {limit}")
    check(big["tokens"] > small["tokens"], f"{name}: a larger wait gives more ({big['tokens']} tokens against {small['tokens']})")

def remote(ev):
    for i, (q, fact) in enumerate(ASK):
        t, s = load(f"{ev}/04-ask-{i}.json"), load(f"{ev}/04-state.json")
        rec = t["recall"]
        check(t["backend"] == "remote" and s["llm"]["remote"]["outcome"] == "ok" and s["llm"]["sampling"]["temperature"] == 0 and fact in t["reply"].lower() and rec["used"] > 0,
              f"Mac server, recall on, \"{q}\": the reply holds \"{fact}\"")
    body = load(f"{ev}/04-body.json")["body"]
    check("[Facts you remember about the user from earlier conversations" in body and "[End of memory]" in body, "the request sent to the Mac server carries the recall block")
    off = load(f"{ev}/04-off-ask-0.json")
    check(ASK[0][1] not in off["reply"].lower(), f"Mac server, recall off, \"{ASK[0][0]}\": the reply does not hold \"{ASK[0][1]}\"")
    off_body = load(f"{ev}/04-off-body.json")["body"]
    check("[Facts you remember" not in off_body, "with recall off the request carries no block")
    first = load(f"{ev}/04-ask-0.json")["recall"]
    check(first.get("readSpeed") is None and first["ceiling"] == first["freeCells"], "before one remote turn is measured only the free cells bound the block")
    later = load(f"{ev}/04-ask-2.json")["recall"]
    check(later.get("readSpeed") is not None, f"after remote turns the endpoint's read speed is measured ({later.get('readSpeed')} tok/s)")
    exact_on, exact_off = load(f"{ev}/04-exact-on.json"), load(f"{ev}/04-exact-off.json")
    check(exact_on["backend"] == "remote" and "4471" in exact_on["recall"]["block"] and exact_on["recall"]["candidates"][0].get("reason") == "text",
          "Mac server: the word \"code\" asked alone is recalled through the text branch")
    check(exact_off["recall"].get("skipped") == "off", "Mac server: the same word with recall off: no block")
    for i, q in enumerate(PLAIN_TURNS):
        t = load(f"{ev}/04-plain-{i}.json")
        want = predicted(q)
        check(want is None or (t["recall"]["used"] > 0) == want, f"Mac server, unrelated turn \"{q}\": {'a block' if t['recall']['used'] else 'no block'} as the calibration decides")
    timebound(ev, "04-t")
    moods(ev, "04", 6)

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "seed":
        print(json.dumps({"turns": [{"role": r, "text": t, "daysAgo": d} for r, t, d in saved()]}))
    elif cmd == "probes": print(json.dumps({"texts": RELATED + [q for q, _ in EXACT] + UNRELATED, "survey": 10}))
    elif cmd == "phone": phone(sys.argv[2], sys.argv[3])
    elif cmd == "local": local(sys.argv[2])
    elif cmd == "timebound": timebound(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "05")
    elif cmd == "smallwait": smallwait(sys.argv[2], sys.argv[3])
    elif cmd == "remote": remote(sys.argv[2])
    sys.exit(1 if fails else 0)
