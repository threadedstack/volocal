#!/usr/bin/env python3
"""Data and checks of validation/t03.sh (automatic recall).
  seed                      -> timeline_seed arguments: forty past turns, three of them the facts asked for later
  probes                    -> recall_probe arguments: questions about saved facts, then unrelated utterances
  calibration <in> <out>    -> checks the gate's decisions and writes the cosine separation
  local <evidence dir>      -> checks the passes with the chat model on the phone
  remote <evidence dir>     -> checks the pass with the Mac server
"""
import json, statistics, sys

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

def top(report):
    return max((c.get("cosine", 0.0) for c in report["candidates"]), default=0.0)

def calibration(src, dst):
    reports = load(src)["reports"]
    rel, unrel = reports[:len(RELATED)], reports[len(RELATED):]
    for (q, fact), r in zip(ASK, rel):
        check(fact in r["block"].lower() and r["tokens"] <= r["cap"], f"asked \"{q}\": the block holds the saved turn ({r['tokens']} tokens, cap {r['cap']})")
    check(all(r["used"] == 0 for r in unrel[:10]), "ten unrelated utterances: no block")
    check(max(r["totalMs"] for r in reports) <= 100, f"the search and the gate take at most 100 ms (slowest {max(r['totalMs'] for r in reports):.0f} ms)")
    out = {"threshold": reports[0]["threshold"], "savedTurns": len(saved()),
           "related": [{"q": r["query"], "topCosine": round(top(r), 3), "block": r["used"] > 0} for r in rel],
           "unrelated": [{"q": r["query"], "topCosine": round(top(r), 3), "block": r["used"] > 0} for r in unrel],
           "searchMs": {"median": round(statistics.median(r["totalMs"] for r in reports), 1), "max": round(max(r["totalMs"] for r in reports), 1)}}
    out["relatedWithBlock"] = sum(x["block"] for x in out["related"])
    out["unrelatedWithBlock"] = sum(x["block"] for x in out["unrelated"])
    json.dump(out, open(dst, "w"), indent=1)
    print(f"calibration: related with a block {out['relatedWithBlock']}/{len(rel)}, unrelated with a block {out['unrelatedWithBlock']}/{len(unrel)}")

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
        check(t["backend"] == "local" and fact in t["reply"].lower() and rec["used"] > 0 and rec["tokens"] <= rec["cap"],
              f"phone model, recall on, \"{q}\": the reply holds \"{fact}\" (block {rec.get('tokens')} tokens)")
    for (q, fact), t in zip(ASK, off_ask):
        check(fact not in t["reply"].lower() and t["recall"].get("skipped") == "off", f"phone model, recall off, \"{q}\": the reply does not hold \"{fact}\"")
    more = [load(f"{ev}/02-more-{i}.json") for i in range(7)]
    blocks = [t["recall"]["used"] for t in on_plain + more]
    check(len(blocks) == 10 and not any(blocks), f"phone model: ten unrelated turns get no block ({blocks})")
    recurrent = on_plain[1]["prefix"]["recurrent"]
    for i in (1, 2):   # plain turn i comes right after asking turn i-1
        before, after, later = on_ask[i - 1]["prefix"], on_plain[i]["prefix"], on_ask[i]["prefix"]
        if recurrent:
            # A recurrent model restores its state as of the previous user message and reads on from there: the turn
            # after a recall turn reads that block once more, and from the turn after that the block is in the reused part.
            # What is read again is that user message (block and question, 30 tokens allowed for the question and the turn markers).
            floor = before["total"] - on_ask[i - 1]["recall"]["tokens"] - 30
            ok = after["mode"] == "checkpoint" and after["reused"] >= floor and later["mode"] == "checkpoint" and later["reused"] >= before["total"]
            check(ok, f"after recall turn {i} everything in front of its user message is reused (next turn reused {after['reused']}, at least {floor}), and the turn after that reuses the block too ({later['reused']} of the recall turn's {before['total']})")
        else:
            check(after["mode"] != "full" and after["reused"] >= before["total"],
                  f"the turn after recall turn {i} reuses its prompt in full (reused {after['reused']} of {after['total']}, the recall turn's prompt was {before['total']})")
    ft = lambda ts: statistics.median(t["firstTokenMs"] for t in ts)
    # Turns that recall nothing and do not follow a recall turn: only the search is added.
    more_on, more_off = more[1:4], [load(f"{ev}/03-more-{i}.json") for i in (1, 2, 3)]
    d_none = ft(more_on) - ft(more_off)
    check(d_none <= 100, f"nothing recalled: first token {ft(more_on):.0f} ms with recall on, {ft(more_off):.0f} ms with it off (+{d_none:.0f} ms, limit 100)")
    # The turn right after a recall turn: a recurrent model reads the block once more, about 0.2 s (plan 4.10).
    d_after = ft(on_plain[1:]) - ft(off_plain[1:])
    limit = 400 if recurrent else 100
    check(d_after <= limit, f"the turn after a recall turn: first token {ft(on_plain[1:]):.0f} ms with recall on, {ft(off_plain[1:]):.0f} ms with it off (+{d_after:.0f} ms, limit {limit})")
    d_ask = ft(on_ask) - ft(off_ask)
    check(d_ask <= 700, f"with a block: first token {ft(on_ask):.0f} ms with recall on, {ft(off_ask):.0f} ms with it off (+{d_ask:.0f} ms, limit 700)")
    moods(ev, "02-on", 12)
    json.dump({"firstTokenMs": {"noneOn": ft(more_on), "noneOff": ft(more_off), "afterRecallOn": ft(on_plain[1:]), "afterRecallOff": ft(off_plain[1:]), "askOn": ft(on_ask), "askOff": ft(off_ask)},
               "blockTokens": [t["recall"]["tokens"] for t in on_ask],
               "recallMs": [round(t["recall"]["totalMs"], 1) for t in on_plain + on_ask]}, open(f"{ev}/local-summary.json", "w"), indent=1)

def remote(ev):
    for i, (q, fact) in enumerate(ASK):
        t, s = load(f"{ev}/04-ask-{i}.json"), load(f"{ev}/04-state.json")
        rec = t["recall"]
        check(t["backend"] == "remote" and s["llm"]["remote"]["outcome"] == "ok" and s["llm"]["sampling"]["temperature"] == 0 and fact in t["reply"].lower() and rec["used"] > 0,
              f"Mac server, recall on, \"{q}\": the reply holds \"{fact}\"")
    off = load(f"{ev}/04-off-ask-0.json")
    check(ASK[0][1] not in off["reply"].lower(), f"Mac server, recall off, \"{ASK[0][0]}\": the reply does not hold \"{ASK[0][1]}\"")
    moods(ev, "04", 6)

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "seed":
        print(json.dumps({"turns": [{"role": r, "text": t, "daysAgo": d} for r, t, d in saved()]}))
    elif cmd == "probes": print(json.dumps({"texts": RELATED + UNRELATED}))
    elif cmd == "calibration": calibration(sys.argv[2], sys.argv[3])
    elif cmd == "local": local(sys.argv[2])
    elif cmd == "remote": remote(sys.argv[2])
    sys.exit(1 if fails else 0)
